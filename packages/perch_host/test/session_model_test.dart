// Switching a running session's model from the phone (session menu → Model…): a terminal
// session gets `/model <name>` typed when it is idle at its prompt; a session the host runs
// gets Claude Code's set_model control request.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:perch_host/src/console_typer.dart';
import 'package:perch_host/src/dialog_screen.dart';
import 'package:perch_host/src/session_manager.dart';
import 'package:perch_protocol/perch_protocol.dart';
import 'package:test/test.dart';

import 'helpers.dart';

final sep = Platform.pathSeparator;

String screen(String name) => File('test${sep}fixtures${sep}screens$sep$name').readAsStringSync();

const cid = 'aaaaaaaa-0000-4000-8000-0000000000aa';
final rule = '─' * 40;
final idleScreen = '● Done.\n$rule\n❯\n$rule\n  ? for shortcuts\n';

void main() {
  late Directory tmp;
  late FakeExternalSessions external;
  late FakeConsoleTyper console;
  late SessionManager manager;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('perch_model_');
    external = FakeExternalSessions();
    console = FakeConsoleTyper(currentScreen: idleScreen);
    manager = SessionManager(launcher: fakeLauncher(), external: external, typer: console, claudeConfigDir: tmp.path);
  });

  tearDown(() async {
    await manager.dispose();
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  /// Claude Code's registry entry for a running session (`<config dir>/sessions/<pid>.json`):
  /// written only in the config folder that session uses.
  void registered(String configDir, int pid) {
    Directory('$configDir${sep}sessions').createSync(recursive: true);
    File('$configDir${sep}sessions$sep$pid.json').writeAsStringSync(jsonEncode({'pid': pid, 'sessionId': cid}));
  }

  Future<void> terminalSession({bool register = true}) async {
    external.entries = [external.entry(pid: 4242, sessionId: cid, cwd: tmp.path)];
    if (register) registered(tmp.path, 4242);
    await manager.list();
  }

  /// Claude Code answers every `/model` typed with "Set model to …" below it.
  void claudeCodeAnswers() {
    console.onAction = (a) {
      if (a.startsWith('type:/model ')) {
        final shown = console.currentScreen ?? '';
        final history = shown.endsWith(idleScreen) ? shown.substring(0, shown.length - idleScreen.length) : '';
        console.currentScreen = '$history❯ ${a.substring(5)}\n  ⎿  Set model to ${a.substring(12)}\n$idleScreen';
      }
    };
  }

  test('a terminal session idle at its prompt gets /model typed', () async {
    await terminalSession();
    claudeCodeAnswers();
    expect(await manager.setModel(cid, ' haiku '), 'Model: haiku');
    expect(console.calls.single, (pid: 4242, text: '/model haiku'));
    expect(await manager.setModel(cid, null), 'Model: your default');
    expect(console.calls.last.text, '/model default');
  });

  test('a busy terminal session or one showing a dialog is not typed into', () async {
    await terminalSession();
    console.currentScreen = screen('question_single.txt');
    await expectLater(manager.setModel(cid, 'opus'), throwsA(isA<StateError>()));
    expect(console.calls, isEmpty);
  });

  test('a tab behind another (Warp) is brought forward before its screen is read', () async {
    await terminalSession();
    console.currentScreen = null; // Warp reads only the tab in front
    console.onBringForward = () => console.currentScreen = idleScreen;
    claudeCodeAnswers();
    expect(await manager.setModel(cid, 'haiku'), 'Model: haiku');
    expect(console.calls.single.text, '/model haiku');
  });

  test('a session whose screen can be read where it is is not brought forward to be refused', () async {
    // Warp: switching the owner's tabs only to say "busy" moved them for nothing.
    await terminalSession();
    console.currentScreen = screen('question_single.txt');
    var forward = 0;
    console.onBringForward = () => forward++;
    await expectLater(manager.setModel(cid, 'opus'), throwsA(isA<StateError>()));
    expect(forward, 0);
  });

  test("the command Perch types (registered as Perch's own typing, not the owner's)", () {
    expect(SessionManager.modelCommand(' haiku '), '/model haiku');
    expect(SessionManager.modelCommand(null), '/model default');
    expect(SessionManager.modelCommand(''), '/model default');
    expect(SessionManager.modelCommand('Default'), '/model default');
  });

  test("Claude Code's confirmation of the switch is answered Yes (the owner asked for it)", () async {
    // Claude Code 2.1.326 asks before switching a conversation cached for the current model.
    await terminalSession();
    manager.modelConfirmWait = const Duration(seconds: 2);
    console.onAction = (a) {
      // An earlier switch's answer is still on screen above: it must not end the watch.
      if (a == 'type:/model sonnet') {
        console.currentScreen = '❯ /model haiku\n  ⎿  Set model to Haiku 5.5\n${screen('model_switch_confirm.txt')}';
      }
      if (a == 'keys:1') console.currentScreen = '  ⎿  Set model to Sonnet 5.5\n$idleScreen';
    };
    expect(await manager.setModel(cid, 'sonnet'), 'Model: sonnet');
    expect(console.presses, ['type:/model sonnet', 'keys:1']);
  });

  group("the owner's default model", () {
    // Claude Code 2.1.326: `/model <name>` also saves <name> as the default for new sessions
    // in the user settings. Model… switches one session: the default is put back.
    File settings() => File('${tmp.path}${sep}settings.json');
    Map<String, dynamic> read() => jsonDecode(settings().readAsStringSync()) as Map<String, dynamic>;
    void claudeCodeSaves(String model) {
      final j = read()..['model'] = model;
      settings().writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(j)}\n');
    }

    test('is put back after Claude Code saved the new one', () async {
      settings().writeAsStringSync('{\n  "model": "opus[1m]",\n  "theme": "dark",\n  "hooks": {}\n}\n');
      await terminalSession();
      manager.modelConfirmWait = const Duration(seconds: 2);
      console.onAction = (a) {
        if (a == 'type:/model sonnet') {
          claudeCodeSaves('sonnet');
          console.currentScreen = '  ⎿  Set model to Sonnet 5.5 and saved as your default for new sessions\n$idleScreen';
        }
      };
      expect(await manager.setModel(cid, 'sonnet'), 'Model: sonnet');
      expect(read(), {'model': 'opus[1m]', 'theme': 'dark', 'hooks': {}});
    });

    test('none before: the saved one is removed again', () async {
      settings().writeAsStringSync('{\n  "theme": "dark"\n}\n');
      await terminalSession();
      manager.modelConfirmWait = const Duration(seconds: 2);
      console.onAction = (a) {
        if (a == 'type:/model haiku') console.currentScreen = screen('model_switch_confirm.txt');
        if (a == 'keys:1') {
          claudeCodeSaves('haiku');
          console.currentScreen = '  ⎿  Set model to Haiku 5.5 and saved as your default for new sessions\n$idleScreen';
        }
      };
      await manager.setModel(cid, 'haiku');
      expect(read(), {'theme': 'dark'});
    });

    test('two switches at once: the default before both comes back', () async {
      settings().writeAsStringSync('{\n  "model": "opus[1m]"\n}\n');
      external.entries = [
        external.entry(pid: 4242, sessionId: cid, cwd: tmp.path),
        external.entry(pid: 4343, sessionId: 'bbbbbbbb-0000-4000-8000-0000000000bb', cwd: tmp.path),
      ];
      registered(tmp.path, 4242);
      registered(tmp.path, 4343);
      await manager.list();
      claudeCodeAnswers();
      final answer = console.onAction!;
      console.onAction = (a) {
        if (a.startsWith('type:/model ')) claudeCodeSaves(a.substring(12));
        answer(a);
      };
      await Future.wait([
        manager.setModel(cid, 'sonnet'),
        manager.setModel('bbbbbbbb-0000-4000-8000-0000000000bb', 'haiku'),
      ]);
      expect(read(), {'model': 'opus[1m]'});
    });

    test('settings Perch cannot read: refused before typing, the file untouched', () async {
      // Before: an unreadable file counted as "no default", so the restore removed `model`.
      const partial = '{\n  "model": "opus[1m]",\n  "theme": ';
      settings().writeAsStringSync(partial);
      await terminalSession();
      claudeCodeAnswers();
      await expectLater(manager.setModel(cid, 'sonnet'),
          throwsA(isA<StateError>().having((e) => e.message, 'message', contains('cannot read'))));
      expect(console.presses, isEmpty);
      expect(settings().readAsStringSync(), partial);
    });

    test('unreadable after the switch: nothing written, and the phone is told', () async {
      settings().writeAsStringSync('{\n  "model": "opus[1m]"\n}\n');
      await terminalSession();
      manager.modelSaveWait = const Duration(milliseconds: 400);
      claudeCodeAnswers();
      final answer = console.onAction!;
      const partial = '{\n  "model": "sonnet",\n  "the';
      console.onAction = (a) {
        if (a == 'type:/model sonnet') settings().writeAsStringSync(partial);
        answer(a);
      };
      final line = await manager.setModel(cid, 'sonnet');
      expect(line, startsWith('Model: sonnet'));
      expect(line, allOf(contains('could not put your default model back'), contains('opus[1m]')));
      expect(settings().readAsStringSync(), partial);
    });

    test('a restore that cannot write is reported with the default it left', () async {
      settings().writeAsStringSync('{\n  "model": "opus[1m]"\n}\n');
      await terminalSession();
      claudeCodeAnswers();
      final answer = console.onAction!;
      console.onAction = (a) {
        if (a == 'type:/model sonnet') {
          claudeCodeSaves('sonnet');
          Process.runSync('chmod', ['444', settings().path]);
          Process.runSync('chmod', ['555', tmp.path]);
        }
        answer(a);
      };
      addTearDown(() => Process.runSync('chmod', ['755', tmp.path]));
      final line = await manager.setModel(cid, 'sonnet');
      Process.runSync('chmod', ['755', tmp.path]);
      expect(line, allOf(contains('could not put your default model back'), contains('now sonnet'), contains('opus[1m]')));
      expect(read(), {'model': 'sonnet'});
    }, skip: Platform.isWindows ? 'POSIX permissions' : null);

    group('is written in one step', () {
      // Claude Code watches settings.json: a half-written file would read as broken.
      void switchSaving(String model) {
        claudeCodeAnswers();
        final answer = console.onAction!;
        console.onAction = (a) {
          if (a == 'type:/model $model') claudeCodeSaves(model);
          answer(a);
        };
      }

      test('a new file renamed over the old one, layout and permissions kept, nothing left over', () async {
        settings().writeAsStringSync('{\n  "theme": "dark",\n  "model": "opus[1m]",\n  "hooks": {}\n}\n');
        Process.runSync('chmod', ['600', settings().path]);
        // A hard link keeps the file as Claude Code left it only if Perch writes a new file.
        Process.runSync('ln', [settings().path, '${tmp.path}${sep}before-restore.json']);
        await terminalSession();
        switchSaving('sonnet');
        expect(await manager.setModel(cid, 'sonnet'), 'Model: sonnet');
        expect(settings().readAsStringSync(), '{\n  "theme": "dark",\n  "model": "opus[1m]",\n  "hooks": {}\n}\n');
        expect(File('${tmp.path}${sep}before-restore.json').readAsStringSync(), contains('"sonnet"'));
        expect(settings().statSync().mode & 0x1ff, 0x180); // 0600
        expect(tmp.listSync().map((e) => e.uri.pathSegments.where((p) => p.isNotEmpty).last).toSet(),
            {'settings.json', 'before-restore.json', 'sessions'});
      });

      test('a settings.json that is a link stays a link (the file it points to is restored)', () async {
        final real = Directory('${tmp.path}${sep}dotfiles')..createSync();
        final target = File('${real.path}${sep}claude-settings.json')
          ..writeAsStringSync('{\n  "model": "opus[1m]"\n}\n');
        Link(settings().path).createSync(target.path);
        await terminalSession();
        switchSaving('haiku');
        await manager.setModel(cid, 'haiku');
        expect(FileSystemEntity.isLinkSync(settings().path), isTrue);
        expect(target.readAsStringSync(), '{\n  "model": "opus[1m]"\n}\n');
        expect(real.listSync(), hasLength(1));
      });
    }, skip: Platform.isWindows ? 'POSIX links and permissions' : null);

    group('when typing did not end cleanly', () {
      // Before: anything but "sent" threw at once, before the restore, although the Enter
      // may have landed and Claude Code saved the new default.
      test('typed but reported not sent: the Enter landed, the default comes back', () async {
        settings().writeAsStringSync('{\n  "model": "opus[1m]"\n}\n');
        await terminalSession();
        manager.modelConfirmWait = const Duration(seconds: 2);
        console.outcome = TypeOutcome.typedNotSent;
        console.result = false; // the plain `type` says "not typed" too
        console.onAction = (a) {
          if (a == 'type:/model sonnet') {
            claudeCodeSaves('sonnet');
            console.currentScreen = '❯ /model sonnet\n  ⎿  Set model to Sonnet 5.5 and saved as your default for new sessions\n$idleScreen';
          }
        };
        expect(await manager.setModel(cid, 'sonnet'), 'Model: sonnet');
        expect(read(), {'model': 'opus[1m]'});
      });

      test('partly typed and no answer: reported like a message, the default still put back', () async {
        settings().writeAsStringSync('{\n  "model": "opus[1m]"\n}\n');
        await terminalSession();
        manager.modelConfirmWait = const Duration(milliseconds: 400);
        console.outcome = TypeOutcome.partial;
        console.onAction = (a) {
          if (a == 'type:/model sonnet') claudeCodeSaves('sonnet');
        };
        await expectLater(manager.setModel(cid, 'sonnet'), throwsA(isA<TypedNotSent>()));
        expect(read(), {'model': 'opus[1m]'});
      });

      test('nothing typed: reported like a message, no wait for a save', () async {
        settings().writeAsStringSync('{\n  "model": "opus[1m]"\n}\n');
        await terminalSession();
        manager.modelSaveWait = const Duration(seconds: 5);
        console.result = false;
        final watch = Stopwatch()..start();
        await expectLater(manager.setModel(cid, 'sonnet'), throwsA(isA<CannotType>()));
        expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
        expect(read(), {'model': 'opus[1m]'});
      });

      test('added after a draft (no Enter): reported like a message, nothing watched', () async {
        settings().writeAsStringSync('{\n  "model": "opus[1m]"\n}\n');
        await terminalSession();
        manager.modelSaveWait = const Duration(seconds: 5);
        console.outcome = TypeOutcome.draft;
        final watch = Stopwatch()..start();
        await expectLater(manager.setModel(cid, 'sonnet'),
            throwsA(isA<TypedNotSent>().having((e) => e.message, 'message', contains('/model sonnet'))));
        expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
        expect(console.presses, ['type:/model sonnet']);
      });
    });

    test('an answer wrapped over two lines and a save a moment later: still put back', () async {
      // Before: the restore ran only if the answer's first line said "saved as your default"
      // or the file had already changed.
      settings().writeAsStringSync('{\n  "model": "opus[1m]"\n}\n');
      await terminalSession();
      manager.modelConfirmWait = const Duration(seconds: 2);
      console.onAction = (a) {
        if (a == 'type:/model sonnet') {
          console.currentScreen =
              '❯ /model sonnet\n  ⎿  Set model to Sonnet 5.5 and saved as your\n     default for new sessions\n$idleScreen';
          Timer(const Duration(milliseconds: 400), () => claudeCodeSaves('sonnet'));
        }
      };
      expect(await manager.setModel(cid, 'sonnet'), 'Model: sonnet');
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(read(), {'model': 'opus[1m]'});
    });

    test('an answer that saves nothing does not wait for a save', () async {
      settings().writeAsStringSync('{\n  "model": "opus"\n}\n');
      await terminalSession();
      manager.modelSaveWait = const Duration(seconds: 5);
      console.onAction = (a) {
        if (a == 'type:/model sonnet') console.currentScreen = '❯ /model sonnet\n  ⎿  Set model to Sonnet 5.5\n$idleScreen';
      };
      final watch = Stopwatch()..start();
      expect(await manager.setModel(cid, 'sonnet'), 'Model: sonnet');
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('a change Claude Code writes while Perch puts the default back is kept', () async {
      // Before: read, change, rename: a write in between was lost.
      settings().writeAsStringSync('{\n  "model": "opus[1m]",\n  "theme": "dark"\n}\n');
      await terminalSession();
      claudeCodeAnswers();
      final answer = console.onAction!;
      console.onAction = (a) {
        if (a == 'type:/model sonnet') claudeCodeSaves('sonnet');
        answer(a);
      };
      var writes = 0;
      manager.beforeModelRestoreWrite = () {
        if (writes++ == 0) {
          final j = read()..['theme'] = 'light';
          settings().writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(j)}\n');
        }
      };
      expect(await manager.setModel(cid, 'sonnet'), 'Model: sonnet');
      expect(read(), {'model': 'opus[1m]', 'theme': 'light'});
      expect(writes, 2);
    });

    test('a default Claude Code left alone stays as it is', () async {
      const text = '{\n  "model": "opus",\n  "theme": "dark"\n}\n';
      settings().writeAsStringSync(text);
      await terminalSession();
      manager.modelConfirmWait = const Duration(milliseconds: 300);
      console.onAction = (a) {
        if (a == 'type:/model sonnet') console.currentScreen = '  ⎿  Set model to Sonnet 5.5\n$idleScreen';
      };
      await manager.setModel(cid, 'sonnet');
      expect(settings().readAsStringSync(), text);
    });
  });

  test('without a confirmation nothing else is pressed', () async {
    await terminalSession();
    manager.modelConfirmWait = const Duration(milliseconds: 300);
    console.onAction = (a) {
      if (a == 'type:/model opus') console.currentScreen = '  ⎿  Set model to Opus 5.5\n$idleScreen';
    };
    expect(await manager.setModel(cid, 'opus'), 'Model: opus');
    expect(console.presses, ['type:/model opus']);
  });

  group('no answer from Claude Code', () {
    // Before: after 3 s the phone was told "Model: …" whatever the screen showed.
    test('is an error, not "done"', () async {
      await terminalSession();
      manager.modelConfirmWait = const Duration(milliseconds: 400);
      console.onAction = (a) {
        if (a == 'type:/model opus') console.currentScreen = '❯ /model opus\n$idleScreen';
      };
      await expectLater(manager.setModel(cid, 'opus'),
          throwsA(isA<StateError>().having((e) => e.message, 'message', contains('did not confirm'))));
      expect(console.presses, ['type:/model opus']);
    });

    test('a confirmation that shows late is still answered', () async {
      // Claude Code can take more than the old 3 s to ask.
      await terminalSession();
      console.onAction = (a) {
        if (a == 'type:/model sonnet') {
          console.currentScreen = '❯ /model sonnet\n$idleScreen';
          Timer(const Duration(milliseconds: 3500), () => console.currentScreen = screen('model_switch_confirm.txt'));
        }
        if (a == 'keys:1') console.currentScreen = '  ⎿  Set model to Sonnet 5.5\n$idleScreen';
      };
      expect(await manager.setModel(cid, 'sonnet'), 'Model: sonnet');
      expect(console.presses, ['type:/model sonnet', 'keys:1']);
    });

    test('a confirmation still showing at the end is cancelled with Esc', () async {
      await terminalSession();
      manager.modelConfirmWait = const Duration(milliseconds: 600);
      console.onAction = (a) {
        if (a == 'type:/model sonnet') console.currentScreen = screen('model_switch_confirm.txt');
        if (a == 'keys:${ConsoleKeys.escape}') console.currentScreen = '❯ /model sonnet\n$idleScreen';
      };
      await expectLater(manager.setModel(cid, 'sonnet'), throwsA(isA<StateError>()));
      expect(console.presses, ['type:/model sonnet', 'keys:1', 'keys:${ConsoleKeys.escape}']);
    });

    test('an answer on a screen that scrolled the earlier one away counts', () async {
      // Before: the answer had to raise the count of answers on the screen, and a scrolled
      // screen with one answer before and one after read as "did not confirm".
      console.currentScreen = '❯ /model haiku\n  ⎿  Set model to Haiku 5.5\n$idleScreen';
      await terminalSession();
      manager.modelConfirmWait = const Duration(milliseconds: 600);
      console.onAction = (a) {
        if (a == 'type:/model sonnet') console.currentScreen = '❯ /model sonnet\n  ⎿  Set model to Sonnet 5.5\n$idleScreen';
      };
      expect(await manager.setModel(cid, 'sonnet'), 'Model: sonnet');
    });

    test('an earlier answer higher on the screen does not count', () async {
      // The screen has not caught up with the command yet: the last `/model` on it is an
      // earlier one, with its answer below.
      const before = '❯ /model haiku\n  ⎿  Set model to Haiku 5.5\n';
      console.currentScreen = '$before$idleScreen';
      await terminalSession();
      manager.modelConfirmWait = const Duration(milliseconds: 400);
      await expectLater(manager.setModel(cid, 'sonnet'), throwsA(isA<StateError>()));
      // The same answer again, below the new command: that one counts.
      console.onAction = (a) {
        if (a == 'type:/model haiku') {
          console.currentScreen = '$before❯ /model haiku\n  ⎿  Set model to Haiku 5.5\n$idleScreen';
        }
      };
      expect(await manager.setModel(cid, 'haiku'), 'Model: haiku');
    });
  });

  group("a session on another Claude Code config folder than the host's", () {
    // Its `/model` saves the default in ITS settings.json, which Perch would not put back.
    test('is refused before anything is typed', () async {
      final other = Directory('${tmp.path}${sep}other-config')..createSync();
      registered(other.path, 4242);
      await terminalSession(register: false);
      claudeCodeAnswers();
      await expectLater(
          manager.setModel(cid, 'sonnet'),
          throwsA(isA<StateError>()
              .having((e) => e.message, 'message', allOf(contains('another Claude Code'), contains('/model sonnet')))));
      expect(console.presses, isEmpty);
    });

    test("a registry entry of another process (a reused pid) does not count", () async {
      Directory('${tmp.path}${sep}sessions').createSync();
      File('${tmp.path}${sep}sessions${sep}4242.json').writeAsStringSync(jsonEncode({'pid': 777, 'sessionId': cid}));
      await terminalSession(register: false);
      claudeCodeAnswers();
      await expectLater(manager.setModel(cid, 'sonnet'), throwsA(isA<StateError>()));
      expect(console.presses, isEmpty);
    });
  });

  test('the confirmation fixture is not taken for an idle prompt or a known dialog', () {
    final s = screen('model_switch_confirm.txt');
    expect(isModelSwitchConfirm(s), isTrue);
    expect(isModelSwitchConfirm(idleScreen), isFalse);
    expect(isModelSwitchConfirm(screen('question_single.txt')), isFalse);
    // A known dialog: no "Claude Code changed" alert while it shows.
    expect(screenDrift(s), isNull);
  });

  test('a terminal Perch cannot type into is refused with what to type there', () async {
    await terminalSession();
    console.operable = false;
    await expectLater(manager.setModel(cid, 'sonnet'),
        throwsA(isA<CannotType>().having((e) => e.message, 'message', contains('Type /model sonnet there'))));
  });

  test('model names are checked, and an unknown session is refused', () async {
    await terminalSession();
    await expectLater(manager.setModel(cid, 'opus; rm -rf'), throwsArgumentError);
    await expectLater(manager.setModel('nope', 'opus'), throwsA(isA<NoSuchSession>()));
    expect(console.calls, isEmpty);
  });

  group('a session the host runs', () {
    Future<(SessionManager, String)> running(String how) async {
      final m = SessionManager(launcher: fakeLauncher(env: {'FAKE_CLAUDE_SET_MODEL': how}), external: FakeExternalSessions());
      addTearDown(m.dispose);
      final s = await m.start(cwd: tmp.path, prompt: 'echo hi');
      await waitUntil(() => m.summaryOf(s.id)!.state == SessionState.idle);
      return (m, s.id);
    }

    test("an error from Claude Code reaches the phone and the model stays", () async {
      final (m, id) = await running('error:Unknown model: opux');
      await expectLater(m.setModel(id, 'opux'),
          throwsA(isA<StateError>().having((e) => e.message, 'message', contains('Unknown model: opux'))));
      expect(m.summaryOf(id)!.model, isNot('opux'));
    });

    test('no answer from Claude Code is an error, not "done"', () async {
      final (m, id) = await running('silent');
      m.modelConfirmWait = const Duration(milliseconds: 500);
      await expectLater(m.setModel(id, 'haiku'),
          throwsA(isA<StateError>().having((e) => e.message, 'message', contains('did not answer'))));
      expect(m.summaryOf(id)!.model, isNot('haiku'));
    });
  });

  test('a session the host runs gets set_model and shows the new model', () async {
    final log = File('${tmp.path}${sep}stdin.txt');
    final m = SessionManager(
        launcher: fakeLauncher(env: {'FAKE_CLAUDE_STDIN_LOG': log.path}), external: FakeExternalSessions());
    addTearDown(m.dispose);
    final s = await m.start(cwd: tmp.path, prompt: 'echo hi');
    await waitUntil(() => m.summaryOf(s.id)!.state == SessionState.idle);
    expect(await m.setModel(s.id, 'haiku'), 'Model: haiku');
    expect(m.summaryOf(s.id)!.model, 'haiku');
    await waitUntil(() => log.existsSync() && log.readAsStringSync().contains('set_model'));
    final req = const LineSplitter()
        .convert(log.readAsStringSync())
        .map((l) => jsonDecode(l) as Map)
        .firstWhere((j) => j['type'] == 'control_request');
    expect(req['request'], {'subtype': 'set_model', 'model': 'haiku'});
    // The session keeps working afterwards (the fake answered the request).
    await m.send(s.id, 'echo again');
    await waitUntil(() => m.history(s.id).events.whereType<AssistantText>().any((e) => e.text == 'echo: echo again'));
  });
}
