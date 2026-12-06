// The setup-token consoles' own steps, with every process call faked: the Mac's visible
// Terminal.app window (opened with a title, read back by its tty, the token wiped from view,
// setup-token stopped and the window closed), and the Windows hidden console (both pids kept,
// nothing left running when the cmd.exe child is not found). No window opens.
import 'dart:io';

import 'package:perch_host/src/console_typer.dart';
import 'package:perch_host/src/setup_token.dart';
import 'package:test/test.dart';

import 'helpers.dart';

/// Records every call; answers from [answer] (stdout) and [exitCode].
class FakeRunner {
  final List<(String, List<String>)> calls = [];
  Object? Function(String executable, List<String> args) answer = (_, _) => '';
  int Function(String executable, List<String> args) exitCode = (_, _) => 0;

  Future<ProcessResult> call(String executable, List<String> args, {Map<String, String>? environment}) async {
    calls.add((executable, args));
    return ProcessResult(1, exitCode(executable, args), answer(executable, args) ?? '', '');
  }

  Iterable<List<String>> of(String executable) => calls.where((c) => c.$1 == executable).map((c) => c.$2);
}

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('perch_stw_'));
  tearDown(() {
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  group('Mac: sign in at the machine (Terminal.app)', () {
    late FakeRunner run;
    late List<String> closeAnswers;

    ScriptSetupTokenConsole console() => ScriptSetupTokenConsole(
        launcher: fakeLauncher(), visible: true, runDir: tmp.path, run: run.call, mac: true, closePoll: Duration.zero);

    setUp(() {
      run = FakeRunner();
      closeAnswers = [];
      run.answer = (exe, args) {
        if (exe != '/usr/bin/osascript') return '';
        if (args[1] == macSignInOpenScript) return '/dev/ttys042\n';
        return closeAnswers.isEmpty ? 'none' : closeAnswers.removeAt(0);
      };
    });

    test('opens a titled window, keeps its tty; the command wipes the screen and scrollback before the shell ends',
        () async {
      final c = console();
      await c.start();
      final open = run.of('/usr/bin/osascript').single;
      expect(open[1], macSignInOpenScript);
      expect(macSignInOpenScript, contains('custom title'));
      expect(macSignInOpenScript, contains('return tty of'));
      final command = open[2];
      expect(command, startsWith('script -q -F '));
      expect(command, contains('setup-token'));
      final after = command.substring(command.lastIndexOf('setup-token'));
      expect(after, contains('clear'));
      expect(after, contains(r"printf '\033[3J'"));
      expect(after.trimRight(), endsWith('exit'));
      expect(open[3], macSignInWindowTitle);
      expect(c.windowTty, '/dev/ttys042');
    });

    test('close: setup-token stopped, then only that window (its tty, its title) closed; the log deleted', () async {
      final c = console();
      await c.start();
      final log = tmp.listSync().whereType<File>().single;
      closeAnswers = ['busy', 'closed'];
      await c.close();
      final kill = run.of('/usr/bin/pkill').single;
      expect(kill.take(2), ['-TERM', '-f']);
      // The console names its log `<runDir>/setup-….log` (this path is Mac-only); a listing on
      // Windows spells the same file with a backslash.
      final logAsNamed = '${tmp.path}/${log.uri.pathSegments.last}';
      expect(RegExp(kill[2]).hasMatch(logAsNamed), isTrue, reason: 'matches the script process by its log file');
      final closes = run.of('/usr/bin/osascript').skip(1).toList();
      expect(closes, hasLength(2), reason: 'waited while setup-token was still ending');
      for (final a in closes) {
        expect(a[1], macSignInCloseScript);
        expect(a.sublist(2), ['/dev/ttys042', macSignInWindowTitle]);
      }
      expect(macSignInCloseScript, contains('busy of'));
      expect(macSignInCloseScript, contains('do script "clear'), reason: 'a shell left at its prompt is wiped and ended first');
      expect(log.existsSync(), isFalse);
    });

    test('Terminal cannot open a window: the log file does not stay behind', () async {
      run.exitCode = (exe, args) => exe == '/usr/bin/osascript' ? 1 : 0;
      final c = console();
      await expectLater(c.start(), throwsA(isA<StateError>()));
      expect(tmp.listSync().whereType<File>(), isEmpty);
    });
  });

  group('Windows: the hidden console', () {
    late FakeRunner run;
    late List<int> killed;

    WindowsSetupTokenConsole console() => WindowsSetupTokenConsole(
        launcher: fakeLauncher(),
        visible: false,
        console: UnsupportedTerminalConsole(),
        run: run.call,
        kill: (pid) async => killed.add(pid));

    setUp(() {
      run = FakeRunner();
      killed = [];
    });

    test('both pids kept; close ends the console window with everything in it', () async {
      run.answer = (_, _) => '4100 4200\r\n';
      final c = console();
      await c.start();
      final script = run.of('powershell.exe').single.last;
      expect(script, contains('conhost.exe'));
      expect(script, contains('for ('), reason: 'looks for the cmd.exe child more than once');
      await c.close();
      expect(killed, containsAll([4100, 4200]));
    });

    test('no cmd.exe child found: the conhost is killed, nothing left running', () async {
      run.answer = (_, _) => '4100\r\n';
      final c = console();
      await expectLater(c.start(), throwsA(isA<StateError>()));
      expect(killed, [4100]);
    });

    test('nothing started at all: an error, nothing to kill', () async {
      run.answer = (_, _) => '';
      final c = console();
      await expectLater(c.start(), throwsA(isA<StateError>()));
      expect(killed, isEmpty);
    });
  });
}
