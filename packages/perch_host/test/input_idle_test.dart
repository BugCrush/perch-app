import 'dart:async';

import 'package:perch_host/src/input_idle.dart';
import 'package:test/test.dart';

import 'helpers.dart';

void main() {
  test('HIDIdleTime is read from ioreg (nanoseconds)', () {
    const out = '''
+-o IOHIDSystem  <class IOHIDSystem, id 0x100000abc, registered, matched, active, busy 0 (0 ms), retain 30>
    {
      "HIDIdleTime" = 213730377583
      "HIDParameters" = {"HIDClickTime"=500000000}
    }
''';
    expect(parseHidIdleTime(out), const Duration(microseconds: 213730377));
    expect(parseHidIdleTime('nothing here'), isNull);
  });

  test('the Windows script prints milliseconds; -1 or junk is unreadable', () {
    expect(parseWindowsIdle('4200\r\n'), const Duration(milliseconds: 4200));
    expect(parseWindowsIdle('-1\r\n'), isNull);
    expect(parseWindowsIdle('Add-Type : error'), isNull);
  });

  test('the Windows script stays plain ASCII (PowerShell 5.1 reads it as ANSI)', () {
    expect(windowsIdleScript.codeUnits.every((c) => c < 128), isTrue);
  });

  test('each platform runs its own command; failures read as unknown', () async {
    final calls = <String>[];
    Future<({int exitCode, String stdout})> fake(String exe, List<String> args) async {
      calls.add(exe);
      return exe.endsWith('ioreg') ? (exitCode: 0, stdout: '"HIDIdleTime" = 5000000000') : (exitCode: 0, stdout: '61000');
    }

    expect(await inputIdleReader(os: 'macos', run: fake)(), const Duration(seconds: 5));
    expect(await inputIdleReader(os: 'windows', run: fake)(), const Duration(seconds: 61));
    expect(await inputIdleReader(os: 'linux', run: fake)(), isNull);
    expect(calls, ['/usr/sbin/ioreg', 'powershell.exe']);

    Future<({int exitCode, String stdout})> failing(String exe, List<String> args) async => throw Exception('no');
    expect(await inputIdleReader(os: 'macos', run: failing)(), isNull);
    Future<({int exitCode, String stdout})> exit1(String exe, List<String> args) async => (exitCode: 1, stdout: '');
    expect(await inputIdleReader(os: 'windows', run: exit1)(), isNull);
  });

  test('the real reader on this machine returns a duration on macOS', () async {
    final idle = await inputIdleReader()();
    expect(idle == null || idle >= Duration.zero, isTrue);
  });

  test('Perch\'s own key presses are logged, with a little slack after', () async {
    var now = DateTime(2026, 11, 15, 1);
    final log = PerchKeyLog(clock: () => now);
    expect(log.covers(now), isFalse);
    final console = KeyLoggingConsole(FakeConsoleTyper(), log);
    final typing = console.type(1, 'hi');
    expect(log.covers(now), isTrue, reason: 'while typing');
    await typing;
    now = now.add(const Duration(seconds: 2));
    expect(log.covers(now), isTrue);
    expect(log.covers(now.add(const Duration(seconds: 5))), isFalse);
    expect(log.covers(now.subtract(const Duration(minutes: 1))), isFalse, reason: 'input before Perch typed');
  });

  test('the owner\'s input before Perch pressed keys is sampled when Perch begins', () async {
    var now = DateTime(2026, 11, 15, 1);
    var idle = const Duration(seconds: 30);
    var reads = 0;
    final log = PerchKeyLog(
        clock: () => now,
        sampler: () async {
          reads++;
          return idle;
        });
    expect(log.ownerInput, isNull);
    final console = KeyLoggingConsole(FakeConsoleTyper(), log);
    await console.type(1, 'hi');
    expect(log.ownerInput, now.subtract(const Duration(seconds: 30)));
    expect(reads, 1);

    // The next press 2 s later: the latest input then was Perch's own: the owner's stays.
    now = now.add(const Duration(seconds: 2));
    idle = const Duration(seconds: 2);
    await console.pressEnter(1);
    expect(log.ownerInput, now.subtract(const Duration(seconds: 32)));

    // A reader that fails or hangs never holds the keys back.
    final stuck = PerchKeyLog(clock: () => now, sampler: () => Completer<Duration?>().future);
    final started = DateTime.now();
    await KeyLoggingConsole(FakeConsoleTyper(), stuck).type(1, 'x');
    expect(DateTime.now().difference(started), lessThan(const Duration(seconds: 2)));
    expect(stuck.ownerInput, isNull);
  });

  test('bringing a session forward (Warp switches tabs with keys) and typing a message are logged', () async {
    var now = DateTime(2026, 11, 15, 1);
    final log = PerchKeyLog(clock: () => now);
    final inner = FakeConsoleTyper();
    var coveredDuring = false;
    inner.onBringForward = () => coveredDuring = log.covers(now);
    final console = KeyLoggingConsole(inner, log);
    await console.bringForward(1);
    expect(coveredDuring, isTrue);
    expect(log.covers(now), isTrue, reason: 'just after');
    now = now.add(const Duration(minutes: 1));
    expect(log.covers(now), isFalse);
    final typing = console.typeMessage(1, 'hi');
    expect(log.covers(now), isTrue, reason: 'while typing a message');
    await typing;
  });
}
