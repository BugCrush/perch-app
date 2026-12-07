// How the manager types into terminal sessions (Terminal.app, Warp, tmux, Windows
// consoles): one operation at a time per session, what happens when a dialog appears or
// Enter fails, the owner's unsent text, and the inbox as the fallback.
import 'dart:convert';
import 'dart:io';

import 'package:perch_host/src/console_typer.dart';
import 'package:perch_host/src/inbox.dart';
import 'package:perch_host/src/session_manager.dart';
import 'package:test/test.dart';

import 'helpers.dart';

const sid = '11111111-2222-4333-8444-555555555555';
final sep = Platform.pathSeparator;
final rule = '─' * 80;
final idleScreen = '● Done.\n$rule\n❯\n$rule\n  ? for shortcuts\n';

void main() {
  late Directory tmp;
  late Directory work;
  late String config;
  late FakeExternalSessions external;
  late FakeConsoleTyper typer;
  late List<(String, String)> writes;
  late SessionManager manager;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('perch_typing_');
    work = Directory('${tmp.path}${sep}work')..createSync();
    config = '${tmp.path}${sep}config';
    final project = Directory('$config${sep}projects${sep}D--projects-example')..createSync(recursive: true);
    File('test${sep}fixtures${sep}transcript$sep$sid.jsonl').copySync('${project.path}$sep$sid.jsonl');
    Directory('$config${sep}sessions').createSync();
    File('$config${sep}sessions${sep}5555.json')
        .writeAsStringSync(jsonEncode({'pid': 5555, 'sessionId': sid, 'messagingSocketPath': '/tmp/cc-socks/5555.sock'}));
    external = FakeExternalSessions();
    typer = FakeConsoleTyper(currentScreen: idleScreen)..operable = true;
    writes = [];
    manager = SessionManager(
      typer: typer,
      launcher: fakeLauncher(),
      external: external,
      claudeConfigDir: config,
      inbox: ClaudeInbox(
          configDir: config,
          available: true,
          write: (p, l) async {
            writes.add((p, l));
            return true;
          }),
    );
    external.entries = [external.entry(pid: 5555, sessionId: sid, cwd: work.path, status: 'idle', name: 'example')];
  });

  tearDown(() async {
    await manager.dispose();
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  group('one operation at a time per session', () {
    test('two messages at once are typed one after the other', () async {
      typer.typeDelay = const Duration(milliseconds: 30);
      await manager.list();
      await Future.wait([manager.send(sid, 'first'), manager.send(sid, 'second')]);
      final typing = typer.actions.where((a) => a.startsWith('type')).toList();
      expect(typing, ['type:first', 'typed:first', 'type:second', 'typed:second']);
      // The second message looked at the screen only after the first was typed.
      final firstDone = typer.actions.indexOf('typed:first');
      final secondType = typer.actions.indexOf('type:second');
      expect(typer.actions.sublist(firstDone, secondType), contains('screen'));
    });

    test('two messages at once are typed in the order they came, however long each check takes', () async {
      // Mac, 2.1.337: two phone messages sent at once into one Terminal.app session were
      // submitted in reverse order (each looked for its terminal before taking the lock).
      typer.typeDelay = const Duration(milliseconds: 10);
      typer.onCanOperate = (n) => Future<void>.delayed(Duration(milliseconds: n == 1 ? 80 : 0));
      await manager.list();
      await Future.wait([manager.send(sid, 'first'), manager.send(sid, 'second')]);
      expect([for (final c in typer.calls) c.text], ['first', 'second']);
    });

    test('Stop waits for a message being typed', () async {
      typer.typeDelay = const Duration(milliseconds: 30);
      await manager.list();
      await Future.wait([manager.send(sid, 'message'), manager.interrupt(sid)]);
      expect(typer.presses, ['type:message', 'typed:message', 'keys:${'\u{E01B}'}']);
    });

    test('withTyping is open to other operations (Model…) and serialises with messages', () async {
      typer.typeDelay = const Duration(milliseconds: 30);
      await manager.list();
      final log = <String>[];
      final sending = manager.send(sid, 'message');
      await waitUntil(() => typer.actions.contains('type:message'));
      await manager.withTyping(5555, () async {
        log.add('model sees ${typer.actions.where((a) => a.startsWith('typed:')).length} typed');
      });
      await sending;
      expect(log, ['model sees 1 typed']);
    });
  });

  group('a message pasted but not submitted', () {
    for (final o in [TypeOutcome.dialog, TypeOutcome.typedNotSent, TypeOutcome.partial]) {
      test('${o.name}: typedNotSent, no take-over, nothing through the inbox', () async {
        typer.outcome = o;
        await manager.list();
        await expectLater(manager.send(sid, 'hello'), throwsA(isA<TypedNotSent>()));
        expect(writes, isEmpty, reason: 'the text is in the box: never a second copy');
        expect(external.kills, isEmpty);
      });
    }
  });

  group("the owner's unsent text in the input box", () {
    final drafted = '● Done.\n$rule\n❯ half a thought\n$rule\n  ? for shortcuts\n';

    test('please continue (automatic) is never typed after it', () async {
      typer
        ..currentScreen = drafted
        ..draft = true;
      await manager.list();
      await expectLater(manager.send(sid, 'please continue', automatic: true), throwsA(isA<CannotType>()));
      expect(typer.calls, isEmpty);
      expect(writes, isEmpty);
      expect(await manager.atPrompt(sid), isFalse);
    });

    test('on a plain screen please continue goes through the inbox and leaves the box alone', () async {
      // Without colours, Claude Code's grey suggested prompt looks like typed text: it used
      // to hold back please continue for ever.
      typer.currentScreen = drafted;
      await manager.list();
      expect(await manager.atPrompt(sid), isTrue);
      await manager.send(sid, 'please continue', automatic: true);
      expect(typer.calls, isEmpty, reason: 'nothing typed into the box');
      expect(writes.single.$2, contains('please continue'));
    });

    test('on a plain screen without an inbox please continue waits until the box text stays the same', () async {
      File('$config${sep}sessions${sep}5555.json').deleteSync();
      typer.currentScreen = drafted;
      await manager.list();
      await expectLater(manager.send(sid, 'please continue', automatic: true), throwsA(isA<CannotType>()));
      expect(await manager.atPrompt(sid), isFalse);
      // The owner types on: the text changes, the wait starts again.
      typer.currentScreen = drafted.replaceFirst('half a thought', 'half a thought more');
      manager.suggestionAfter = const Duration(milliseconds: 200);
      expect(await manager.atPrompt(sid), isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      // The same words all along: Claude Code's suggestion, not someone typing.
      expect(await manager.atPrompt(sid), isTrue);
      await manager.send(sid, 'please continue', automatic: true);
      expect(typer.calls.single.text, 'please continue');
      expect(writes, isEmpty);
    });

    test('a phone message on a plain screen is still checked strictly (typed, then the paste check)', () async {
      typer.currentScreen = drafted;
      await manager.list();
      await manager.send(sid, 'hello');
      expect(typer.calls.single.text, 'hello');
      expect(writes, isEmpty);
    });

    test('a console that can tell typed text from a suggestion refuses a phone message', () async {
      typer
        ..currentScreen = drafted
        ..draft = true;
      await manager.list();
      await expectLater(manager.send(sid, 'hello'), throwsA(isA<OwnerTyping>()));
      expect(typer.calls, isEmpty);
    });

    test('grey text a console can read as a suggestion does not stop please continue', () async {
      typer
        ..currentScreen = drafted
        ..draft = false;
      await manager.list();
      await manager.send(sid, 'please continue', automatic: true);
      expect(typer.calls.single.text, 'please continue');
    });

    test('on a plain screen a phone message is typed and the check after the paste decides', () async {
      typer
        ..currentScreen = drafted
        ..outcome = TypeOutcome.draft;
      await manager.list();
      await expectLater(manager.send(sid, 'hello'), throwsA(isA<TypedNotSent>()));
    });
  });

  test('whether Perch can operate a terminal is asked again after a while', () async {
    typer.operable = false;
    expect(await manager.canOperateCached(5555), isFalse);
    typer.operable = true;
    expect(await manager.canOperateCached(5555), isFalse, reason: 'remembered');
    manager.operableFor = Duration.zero;
    expect(await manager.canOperateCached(5555), isTrue);
  });
}
