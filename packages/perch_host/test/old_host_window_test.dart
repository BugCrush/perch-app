// The window a 1.1.0 Mac host leaves when it switches through the old kickstart route: the
// setup step records the old host's pid and terminal, the new host closes that window only
// when everything says it is the leftover. Fake process runner only: no AppleScript ever
// runs against Terminal here.
import 'dart:convert';
import 'dart:io';

import 'package:perch_host/src/old_host_window.dart';
import 'package:test/test.dart';

class FakeRunner {
  final calls = <List<String>>[];
  final Map<String, ProcessResult Function(List<String> args)> answers = {};
  Future<ProcessResult> call(String exe, List<String> args) async {
    calls.add([exe, ...args]);
    final a = answers[exe];
    return a == null ? ProcessResult(0, 1, '', '') : a(args);
  }

  List<List<String>> get osascripts => calls.where((c) => c.first == '/usr/bin/osascript').toList();
}

void main() {
  late Directory state;
  late FakeRunner runner;
  final now = DateTime.utc(2026, 11, 28, 12);
  final sep = Platform.pathSeparator;
  File record() => File('${state.path}$sep$oldHostWindowFile');

  setUp(() {
    state = Directory.systemTemp.createTempSync('perch_oldwin_');
    runner = FakeRunner();
  });
  tearDown(() => state.deleteSync(recursive: true));

  /// ps answers: the old host (4242) on ttys004 (alive or not), this host (777) on ttys009.
  void processes({bool oldAlive = false, String ownTty = 'ttys009'}) {
    runner.answers['/bin/ps'] = (args) {
      final pid = args.last;
      if (args[1] == 'tty=') {
        return ProcessResult(0, 0, pid == '777' ? '$ownTty\n' : 'ttys004\n', '');
      }
      final alive = pid == '777' || (pid == '4242' && oldAlive);
      return ProcessResult(0, alive ? 0 : 1, alive ? '$pid\n' : '', '');
    };
    runner.answers['/usr/bin/osascript'] = (_) => ProcessResult(0, 0, '1\n', '');
  }

  void write(OldHostWindow w) => record().writeAsStringSync(jsonEncode(w.toJson()));

  test('the setup step records the pid and terminal of the host listening on the port', () async {
    runner.answers['/usr/sbin/lsof'] = (args) {
      expect(args, ['-t', '-iTCP:8787', '-sTCP:LISTEN']);
      return ProcessResult(0, 0, '4242\n', '');
    };
    processes();
    expect(await recordOldHostWindow(state.path, 8787, run: runner.call, clock: () => now), isTrue);
    final w = OldHostWindow.fromJson(jsonDecode(record().readAsStringSync()))!;
    expect(w.pid, 4242);
    expect(w.tty, '/dev/ttys004');
    expect(w.at, now);
    expect(runner.osascripts, isEmpty);
  });

  test('nothing is recorded when no host listens or it has no terminal', () async {
    runner.answers['/usr/sbin/lsof'] = (_) => ProcessResult(0, 1, '', '');
    expect(await recordOldHostWindow(state.path, 8787, run: runner.call), isFalse);
    runner.answers['/usr/sbin/lsof'] = (_) => ProcessResult(0, 0, '4242\n', '');
    runner.answers['/bin/ps'] = (_) => ProcessResult(0, 0, '??\n', '');
    expect(await recordOldHostWindow(state.path, 8787, run: runner.call), isFalse);
    expect(record().existsSync(), isFalse);
  });

  group('the decision', () {
    final rec = OldHostWindow(pid: 4242, tty: '/dev/ttys004', at: now);
    String? veto({OldHostWindow? r, DateTime? at, bool oldAlive = false}) =>
        leftoverWindowVeto(r ?? rec, now: at ?? now.add(const Duration(minutes: 2)), oldAlive: oldAlive);

    test('every condition must hold', () {
      expect(veto(), isNull);
      expect(leftoverWindowVeto(null, now: now, oldAlive: false), isNotNull);
      expect(veto(at: now.add(const Duration(minutes: 31))), contains('too old'));
      expect(veto(at: now.subtract(const Duration(minutes: 1))), contains('too old'), reason: 'from the future');
      expect(veto(oldAlive: true), contains('still runs'));
    });
  });

  group('the new host at serve', () {
    Future<String?> close({String title = 'Perch host'}) => closeOldHostWindow(
        stateDir: state.path, title: title, ownPid: 777, run: runner.call, clock: () => now.add(const Duration(minutes: 1)));

    test('closes the leftover window with one AppleScript run naming its terminal and the title, then forgets it',
        () async {
      processes();
      write(OldHostWindow(pid: 4242, tty: '/dev/ttys004', at: now));
      expect(await close(), contains('Closed'));
      final run = runner.osascripts.single;
      expect(run.sublist(1), ['-e', closeFinishedWindowScript, '/dev/ttys004', 'Perch host']);
      expect(record().existsSync(), isFalse);
      expect(await close(), isNull, reason: 'once only');
    });

    test('a new window on the same terminal as the old one does not stop it', () async {
      // Mac, real 1.1.0 -> 1.2.0: the old window's shell ended, macOS gave its terminal
      // (/dev/ttys016) to the new host's window, and the new host took the leftover for its
      // own window and left it open. The AppleScript tells them apart: only a window that is
      // not busy and runs no process is closed, which the host's own window never is.
      processes(ownTty: 'ttys004');
      write(OldHostWindow(pid: 4242, tty: '/dev/ttys004', at: now));
      expect(await close(), contains('Closed'));
      expect(runner.osascripts.single.sublist(1), ['-e', closeFinishedWindowScript, '/dev/ttys004', 'Perch host']);
      expect(closeFinishedWindowScript, contains('(busy of t is false) and ((count of (processes of t)) is 0)'));
    });

    test('tries a few times while the old window still finishes, then gives up', () async {
      processes();
      var closedOnTry = 3;
      runner.answers['/usr/bin/osascript'] = (_) => ProcessResult(0, 0, --closedOnTry == 0 ? '1\n' : '0\n', '');
      write(OldHostWindow(pid: 4242, tty: '/dev/ttys004', at: now));
      expect(
          await closeOldHostWindow(
              stateDir: state.path,
              title: 'Perch host',
              ownPid: 777,
              run: runner.call,
              clock: () => now,
              retryDelay: Duration.zero),
          contains('Closed'));
      expect(runner.osascripts, hasLength(3));

      runner.answers['/usr/bin/osascript'] = (_) => ProcessResult(0, 0, '0\n', '');
      runner.calls.clear();
      write(OldHostWindow(pid: 4242, tty: '/dev/ttys004', at: now));
      expect(
          await closeOldHostWindow(
              stateDir: state.path,
              title: 'Perch host',
              ownPid: 777,
              run: runner.call,
              clock: () => now,
              retryDelay: Duration.zero),
          contains('No finished window'));
      expect(runner.osascripts, hasLength(5));
    });

    test('leaves it alone (and forgets the record) when the old host still runs, it is its own, or the record is old',
        () async {
      processes(oldAlive: true);
      write(OldHostWindow(pid: 4242, tty: '/dev/ttys004', at: now));
      expect(await close(), contains('still runs'));

      processes();
      write(OldHostWindow(pid: 4242, tty: '/dev/ttys004', at: now.subtract(const Duration(hours: 1))));
      expect(await close(), contains('too old'));

      write(OldHostWindow(pid: 4242, tty: '/dev/ttys004', at: now));
      expect(await close(title: ''), contains('no autostart title'));

      record().writeAsStringSync('{not json');
      expect(await close(), contains('no record'));

      record().writeAsStringSync(jsonEncode({'pid': 4242, 'tty': 'ttys004', 'at': now.toIso8601String()}));
      expect(await close(), contains('no record'), reason: 'a terminal that is not a /dev path');

      expect(runner.osascripts, isEmpty);
      expect(record().existsSync(), isFalse);
    });
  });

  test('the AppleScript checks terminal, busy, processes and title together, and only closes', () {
    final s = closeFinishedWindowScript;
    final cond = s.split('\n').singleWhere((l) => l.trim().startsWith('if '));
    for (final part in [
      'tty of t is theTty',
      'busy of t is false',
      '(count of (processes of t)) is 0',
      'name of window i contains theTitle',
    ]) {
      expect(cond, contains(part));
    }
    expect(cond.split(' and ').length, 4);
    expect(s, contains('repeat with i from (count of windows) to 1 by -1'));
    expect(s.contains('activate'), isFalse);
    expect(s.contains('do script'), isFalse);
    expect(RegExp(r'\bclose\b').allMatches(s).length, 1);
  });
}
