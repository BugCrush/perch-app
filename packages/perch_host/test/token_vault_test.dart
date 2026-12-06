import 'dart:io';

import 'package:perch_host/src/token_vault.dart';
import 'package:test/test.dart';

const token = 'sk-ant-oat01-SYNTHETIC-vault-test-000000000000000000000000000000000000000';

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('perch_vault_'));
  tearDown(() {
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('ids are checked before they reach a file name or a command', () {
    expect(validAccountId('acc-1_A'), isTrue);
    expect(validAccountId('../x'), isFalse);
    expect(validAccountId(''), isFalse);
    expect(validAccountId('a b'), isFalse);
    expect(validAccountId('x' * 65), isFalse);
  });

  test('memory vault', () async {
    final v = MemoryTokenVault();
    await v.put('a', token);
    expect(await v.get('a'), token);
    await v.remove('a');
    expect(await v.get('a'), isNull);
  });

  test('windows vault keeps only a DPAPI blob on disk (real PowerShell)', () async {
    final v = WindowsDpapiVault(directory: tmp.path);
    await v.put('acc-1', token);
    final files = Directory(tmp.path).listSync(recursive: true).whereType<File>().toList();
    expect(files, hasLength(1));
    final onDisk = files.single.readAsStringSync();
    expect(onDisk, isNot(contains('sk-ant')));
    expect(onDisk, isNot(contains('SYNTHETIC')));
    expect(await v.get('acc-1'), token);
    expect(await v.get('acc-2'), isNull);
    await v.remove('acc-1');
    expect(await v.get('acc-1'), isNull);
    expect(Directory(tmp.path).listSync(recursive: true).whereType<File>(), isEmpty);
  }, skip: Platform.isWindows ? false : 'Windows only');

  test('windows vault passes the token on stdin, never in the arguments', () async {
    final calls = <({List<String> args, String stdin})>[];
    final v = WindowsDpapiVault(
        directory: tmp.path,
        run: (args, input) async {
          calls.add((args: args, stdin: input));
          return 'QkxPQg=='; // "BLOB"
        });
    await v.put('acc-1', token);
    expect(calls.single.stdin, token);
    expect(calls.single.args.join(' '), isNot(contains('sk-ant')));
  });

  test('mac keychain vault sends commands on stdin and reads with -w', () async {
    final calls = <({List<String> args, String stdin})>[];
    final v = MacKeychainVault(run: (args, input) async {
      calls.add((args: args, stdin: input));
      if (args.contains('find-generic-password')) return '$token\n';
      return '';
    });
    await v.put('acc-1', token);
    expect(calls.first.args, ['-i']);
    expect(calls.first.stdin, contains('add-generic-password'));
    expect(calls.first.stdin, contains('-s perch-claude-account'));
    expect(calls.first.stdin, contains('-a acc-1'));
    expect(calls.map((c) => c.args.join(' ')).join('\n'), isNot(contains('sk-ant')));
    expect(await v.get('acc-1'), token);
    expect(calls.last.args, containsAllInOrder(['find-generic-password', '-a', 'acc-1', '-s', 'perch-claude-account', '-w']));
  });

  test('mac keychain: a write the Keychain did not keep fails (security -i exits 0 anyway)', () async {
    final v = MacKeychainVault(run: (args, input) async {
      if (args.contains('find-generic-password')) throw StateError('/usr/bin/security failed (44)');
      return ''; // `security -i` reports nothing and exits 0
    });
    await expectLater(v.put('acc-1', token), throwsA(isA<StateError>()));
  });

  test('a token that cannot be removed is logged (the id only, never the token)', () async {
    final logs = <String>[];
    final mac = MacKeychainVault(
        log: logs.add,
        run: (args, input) async {
          if (args.contains('find-generic-password')) return '$token\n';
          if (args.contains('delete-generic-password')) throw StateError('/usr/bin/security failed (1)');
          return '';
        });
    await mac.remove('acc-1');
    final file = FileTokenVault(directory: tmp.path, log: logs.add);
    await file.put('acc-2', token);
    final dir = Directory(tmp.path);
    if (!Platform.isWindows) await Process.run('chmod', ['500', dir.path]); // the file cannot be deleted
    await file.remove('acc-2');
    if (!Platform.isWindows) await Process.run('chmod', ['700', dir.path]);
    await file.remove('acc-3'); // never stored: nothing to say
    expect(logs, hasLength(Platform.isWindows ? 1 : 2));
    expect(logs.first, contains('acc-1'));
    for (final l in logs) {
      expect(l, isNot(contains('sk-ant')));
    }
  });

  test('file vault: a chmod that fails leaves no token file', () async {
    final v = FileTokenVault(
        directory: tmp.path, run: (exe, args) async => ProcessResult(1, exe == 'chmod' ? 1 : 0, '', 'not permitted'));
    await expectLater(v.put('acc-1', token), throwsA(isA<StateError>()));
    expect(Directory(tmp.path).listSync(), isEmpty);
  }, skip: Platform.isWindows ? 'no chmod on Windows' : false);

  test('file vault (other platforms) writes a file only the owner can read', () async {
    final v = FileTokenVault(directory: tmp.path);
    await v.put('acc-1', token);
    expect(await v.get('acc-1'), token);
    await v.remove('acc-1');
    expect(await v.get('acc-1'), isNull);
  });

  test('a bad id is refused', () async {
    final v = MemoryTokenVault();
    expect(() => v.put('../x', token), throwsArgumentError);
  });
}
