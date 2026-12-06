// One terminal session is typed into by one operation at a time: two phone messages, a
// message and a card answer, the limit tracker's "please continue", the board's notes.
import 'dart:async';

import 'package:perch_host/src/typing_lock.dart';
import 'package:test/test.dart';

void main() {
  test('operations on one pid run one after the other, never interleaved', () async {
    final locks = TypingLocks();
    final log = <String>[];
    Future<void> op(String name) => locks.run(7, () async {
          log.add('$name start');
          await Future<void>.delayed(const Duration(milliseconds: 20));
          log.add('$name end');
        });
    await Future.wait([op('a'), op('b'), op('c')]);
    expect(log, ['a start', 'a end', 'b start', 'b end', 'c start', 'c end']);
  });

  test('a hold on one set of locks does not pass through another set with the same number', () async {
    final sessions = TypingLocks(), apps = TypingLocks();
    final log = <String>[];
    final other = apps.run(5, () async {
      log.add('app op start');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      log.add('app op end');
    });
    await sessions.run(5, () => apps.run(5, () async => log.add('inside')));
    await other;
    expect(log, ['app op start', 'app op end', 'inside']);
  });

  test('different pids do not wait for each other', () async {
    final locks = TypingLocks();
    final log = <String>[];
    final gate = Completer<void>();
    final a = locks.run(1, () async {
      log.add('1 start');
      await gate.future;
      log.add('1 end');
    });
    await locks.run(2, () async => log.add('2'));
    gate.complete();
    await a;
    expect(log, ['1 start', '2', '1 end']);
  });

  test('a failing operation releases the lock and passes its error on', () async {
    final locks = TypingLocks();
    final first = locks.run<void>(3, () async => throw StateError('no'));
    final second = locks.run(3, () async => 'ok');
    await expectLater(first, throwsStateError);
    expect(await second, 'ok');
  });

  test('a nested operation on the same pid inside the lock does not wait for itself', () async {
    final locks = TypingLocks();
    final r = await locks.run(4, () => locks.run(4, () async => 'inner')).timeout(const Duration(seconds: 1));
    expect(r, 'inner');
  });

  test('a timer started inside the lock and fired after it waits like anyone else', () async {
    final locks = TypingLocks();
    final log = <String>[];
    final fired = Completer<void>();
    await locks.run(5, () async {
      Timer(const Duration(milliseconds: 10), () async {
        await locks.run(5, () async {
          log.add('timer');
        });
        fired.complete();
      });
    });
    final holding = locks.run(5, () async {
      log.add('holder start');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      log.add('holder end');
    });
    await holding;
    await fired.future;
    expect(log, ['holder start', 'holder end', 'timer']);
  });

  test('isHeld tells whether an operation on the pid is running or waiting', () async {
    final locks = TypingLocks();
    expect(locks.isBusy(9), isFalse);
    final gate = Completer<void>();
    final f = locks.run(9, () => gate.future);
    expect(locks.isBusy(9), isTrue);
    gate.complete();
    await f;
    expect(locks.isBusy(9), isFalse);
  });
}
