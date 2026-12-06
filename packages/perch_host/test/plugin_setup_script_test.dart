// The Perch plugin's setup step (claude_plugin/perch/hooks/perch-setup.sh), run with the real
// sh (Git Bash on Windows) against a local web server playing the GitHub Release: it
// downloads the host build of the plugin's version, checks its SHA-256, unpacks it into the
// state folder, and skips work it need not do. PERCH_SETUP_DRY keeps it from running the
// downloaded host. Windows and macOS (Apple Silicon) only, like the release builds.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:perch_host/src/hooks.dart';
import 'package:test/test.dart';

final sep = Platform.pathSeparator;

String? shell() {
  if (!Platform.isWindows) return '/bin/sh';
  for (final p in [r'C:\Program Files\Git\bin\bash.exe', r'C:\Program Files (x86)\Git\bin\bash.exe']) {
    if (File(p).existsSync()) return p;
  }
  return null;
}

void main() {
  final supported = Platform.isWindows || (Platform.isMacOS && !Platform.version.contains('x64'));
  late Directory tmp;
  late HttpServer web;
  late Directory plugin;
  late Directory state;
  final served = <String, List<int>>{};
  final requests = <String>[];

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('perch_setupsh_');
    plugin = Directory('${tmp.path}${sep}plugin')..createSync();
    Directory('${plugin.path}$sep.claude-plugin').createSync();
    File('${plugin.path}$sep.claude-plugin${sep}plugin.json').writeAsStringSync('{\n  "name": "perch",\n  "version": "9.8.7"\n}\n');
    Directory('${plugin.path}${sep}hooks').createSync();
    File('${plugin.path}${sep}hooks${sep}perch-setup.sh')
        .writeAsStringSync(File('claude_plugin/perch/hooks/perch-setup.sh').readAsStringSync().replaceAll('\r\n', '\n'));
    state = Directory('${tmp.path}${sep}state');
    served.clear();
    requests.clear();
    web = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    web.listen((r) async {
      requests.add(r.uri.path);
      final body = served[r.uri.path];
      if (body == null) {
        r.response.statusCode = 404;
      } else {
        r.response.add(body);
      }
      await r.response.close();
    });
  });

  tearDown(() async {
    await web.close(force: true);
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  /// A release archive holding a fake host and a board page, served with its checksum.
  Future<String> publish({bool badSum = false}) async {
    final content = Directory('${tmp.path}${sep}content')..createSync();
    final exe = Platform.isWindows ? 'perch_host.exe' : 'perch_host';
    File('${content.path}$sep$exe').writeAsStringSync('fake host');
    File('${content.path}${sep}board${sep}index.html')
      ..createSync(recursive: true)
      ..writeAsStringSync('<html></html>');
    final asset = Platform.isWindows ? 'perch-host-9.8.7-windows-x64.zip' : 'perch-host-9.8.7-macos-arm64.tar.gz';
    final archive = '${tmp.path}$sep$asset';
    final r = Platform.isWindows
        ? await Process.run('${Platform.environment['SYSTEMROOT'] ?? r'C:\Windows'}\\System32\\tar.exe',
            ['-a', '-cf', archive, '-C', content.path, '.'])
        : await Process.run('tar', ['-czf', archive, '-C', content.path, '.']);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    final bytes = File(archive).readAsBytesSync();
    final sum = badSum ? '0' * 64 : sha256.convert(bytes).toString();
    served['/v9.8.7/$asset'] = bytes;
    served['/v9.8.7/SHA256SUMS.txt'] = utf8.encode('$sum  $asset\n${'1' * 64}  perch-9.8.7.apk\n');
    return asset;
  }

  Future<String> runSetup({Map<String, String> env = const {}}) async {
    final cmd = perchPluginSetupCommand().replaceAll(r'${CLAUDE_PLUGIN_ROOT}', plugin.path.replaceAll(r'\', '/'));
    final r = await Process.run(shell()!, ['-c', cmd], environment: {
      'PERCH_STATE_DIR': state.path,
      'PERCH_RELEASE_URL': 'http://127.0.0.1:${web.port}',
      'PERCH_RELEASE_REPO': 'nobody/none',
      'PERCH_SETUP_DRY': '1',
      // Never the real gh: a failed download must fail.
      'PATH': Platform.isWindows ? r'C:\Program Files\Git\usr\bin;C:\Windows\System32' : '/usr/bin:/bin',
      ...env,
    });
    expect(r.exitCode, 0, reason: 'the hook never fails the session');
    final log = File('${state.path}${sep}setup.log');
    return log.existsSync() ? log.readAsStringSync() : '';
  }

  test('downloads_checks_and_unpacks_the_release_of_the_plugins_version', () async {
    await publish();
    final log = await runSetup();
    expect(log, contains('Perch 9.8.7'));
    expect(log, contains('Unpacked into'));
    expect(log, contains('Dry run: would run'));
    final out = '${state.path}${sep}releases${sep}9.8.7';
    expect(File('$out$sep${Platform.isWindows ? 'perch_host.exe' : 'perch_host'}').readAsStringSync(), 'fake host');
    expect(File('$out${sep}board${sep}index.html').existsSync(), isTrue);
    expect(Directory('${state.path}${sep}releases$sep.lock').existsSync(), isFalse, reason: 'lock released');
    expect(Directory('${state.path}${sep}releases$sep.download-9.8.7').existsSync(), isFalse);
  }, skip: supported && shell() != null ? false : 'Windows and macOS on Apple Silicon only');

  test('a_state_folder_with_letters_outside_the_code_page_installs_too', () async {
    // %APPDATA% holds the Windows account's name (Cyrillic, Chinese, …). Git Bash puts its
    // MinGW curl first on PATH, and it, like Windows' tar.exe, opens files named on its
    // command line in the ANSI code page: such a folder failed every download.
    await publish();
    state = Directory('${tmp.path}${sep}stäte фото');
    final log = await runSetup(env: {
      'PERCH_STATE_DIR': state.path,
      if (Platform.isWindows)
        'PATH': r'C:\Program Files\Git\mingw64\bin;C:\Program Files\Git\usr\bin;C:\Windows\System32',
    });
    expect(log, contains('Unpacked into'));
    final out = '${state.path}${sep}releases${sep}9.8.7';
    expect(File('$out$sep${Platform.isWindows ? 'perch_host.exe' : 'perch_host'}').readAsStringSync(), 'fake host');
    expect(File('$out${sep}board${sep}index.html').existsSync(), isTrue);
  }, skip: supported && shell() != null ? false : 'Windows and macOS on Apple Silicon only');

  test('the_release_repository_comes_from_plugin_json_unless_overridden', () async {
    await publish();
    File('${plugin.path}$sep.claude-plugin${sep}plugin.json').writeAsStringSync(
        '{\n  "name": "perch",\n  "version": "9.8.7",\n  "repository": "https://github.com/some-friend/perch-fork.git"\n}\n');
    var log = await runSetup(env: {'PERCH_RELEASE_REPO': ''});
    expect(log, contains('from some-friend/perch-fork'));
    Directory('${state.path}${sep}releases').deleteSync(recursive: true);
    log = await runSetup(env: {'PERCH_RELEASE_REPO': 'other/repo'});
    expect(log, contains('from other/repo'));
  }, skip: supported && shell() != null ? false : 'Windows and macOS on Apple Silicon only');

  test('a_wrong_checksum_installs_nothing', () async {
    await publish(badSum: true);
    final log = await runSetup();
    expect(log, contains('does not match'));
    expect(Directory('${state.path}${sep}releases${sep}9.8.7').existsSync(), isFalse);
  }, skip: supported && shell() != null ? false : 'Windows and macOS on Apple Silicon only');

  test('a_folder_in_use_is_never_half_deleted_and_setup_runs_from_it', () async {
    // The same release runs from its folder (no `installed` marker: an earlier run was cut
    // short). Windows cannot move or delete a running host's folder; on the Mac the folder is
    // made immutable to play that.
    await publish();
    final out = '${state.path}${sep}releases${sep}9.8.7';
    final exe = Platform.isWindows ? 'perch_host.exe' : 'perch_host';
    File('$out$sep$exe')
      ..createSync(recursive: true)
      ..writeAsStringSync('running host');
    File('$out${sep}board${sep}index.html')
      ..createSync(recursive: true)
      ..writeAsStringSync('<html>running</html>');
    final locked = Platform.isMacOS
        ? await Process.run('chflags', ['uchg', out])
        : null;
    addTearDown(() async {
      if (Platform.isMacOS) await Process.run('chflags', ['-R', 'nouchg', state.path]);
    });
    if (locked != null && locked.exitCode != 0) {
      markTestSkipped('chflags failed: ${locked.stderr}');
      return;
    }
    if (Platform.isWindows) {
      markTestSkipped('needs a running host to hold the folder (live Windows check)');
      return;
    }
    final log = await runSetup();
    expect(File('$out${sep}board${sep}index.html').readAsStringSync(), '<html>running</html>',
        reason: 'nothing of the running copy is deleted');
    expect(File('$out$sep$exe').readAsStringSync(), 'running host');
    expect(log, contains('keeping that copy'));
    expect(log, isNot(contains('Unpacked into')));
    expect(log, contains('Dry run: would run $out$sep$exe setup'.replaceAll(sep, '/')));
    expect(Directory('$out.new').existsSync(), isFalse);
    expect(Directory('${state.path}${sep}releases$sep.download-9.8.7').existsSync(), isFalse);
  }, skip: supported && shell() != null ? false : 'Windows and macOS on Apple Silicon only');

  test('a_release_replaces_an_existing_folder_of_the_same_version_whole', () async {
    await publish();
    final out = '${state.path}${sep}releases${sep}9.8.7';
    File('$out${sep}stale.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('old');
    final log = await runSetup();
    expect(log, contains('Unpacked into'));
    expect(File('$out${sep}stale.txt').existsSync(), isFalse);
    expect(File('$out${sep}board${sep}index.html').existsSync(), isTrue);
    expect(Directory('$out.old').existsSync(), isFalse);
  }, skip: supported && shell() != null ? false : 'Windows and macOS on Apple Silicon only');

  test('an_older_plugin_never_installs_its_release_over_a_newer_one', () async {
    await publish();
    Directory(state.path).createSync(recursive: true);
    for (final newer in ['9.9.0', '9.8.10', '10.0.0']) {
      File('${state.path}${sep}autostart.json').writeAsStringSync('{"setup": {"exe": "x", "release": "$newer"}}');
      await runSetup();
      expect(requests, isEmpty, reason: 'autostart runs $newer');
    }
    File('${state.path}${sep}autostart.json').writeAsStringSync('{"setup": {"exe": "x", "release": "9.8.7"}}');
    await runSetup();
    expect(requests, isNotEmpty, reason: 'the same version (not marked installed) is set up again');
  }, skip: supported && shell() != null ? false : 'Windows and macOS on Apple Silicon only');

  test('a_lock_left_by_a_killed_setup_is_taken_over_at_once_a_live_one_is_respected', () async {
    await publish();
    final lock = Directory('${state.path}${sep}releases$sep.lock')..createSync(recursive: true);
    // A live setup (this test's own process id stands in).
    File('${lock.path}${sep}pid').writeAsStringSync('$pid\n');
    await runSetup();
    expect(requests, isEmpty);
    // Just taken, no id yet: respected too.
    File('${lock.path}${sep}pid').deleteSync();
    await runSetup();
    expect(requests, isEmpty);
    // Killed: its process is gone.
    final gone = await Process.start(shell()!, ['-c', 'exit 0']);
    await gone.exitCode;
    File('${lock.path}${sep}pid').writeAsStringSync('${gone.pid}\n');
    final log = await runSetup();
    expect(requests, isNotEmpty);
    expect(log, contains('Unpacked into'));
    expect(lock.existsSync(), isFalse, reason: 'released again');
  }, skip: supported && shell() != null && !Platform.isWindows ? false : 'macOS (Git Bash pids differ from Windows pids)');

  test('nothing_is_downloaded_when_installed_on_a_developer_machine_or_turned_off', () async {
    await publish();
    // Installed already.
    File('${state.path}${sep}releases${sep}9.8.7${sep}installed').createSync(recursive: true);
    await runSetup();
    expect(requests, isEmpty);
    Directory('${state.path}${sep}releases').deleteSync(recursive: true);
    // Turned off.
    await runSetup(env: {'PERCH_NO_SETUP': '1'});
    expect(requests, isEmpty);
    // Autostart runs a host built from the repo.
    File('${state.path}${sep}autostart.json').writeAsStringSync('{"setup": {"exe": "x", "repo": "y"}}');
    await runSetup();
    expect(requests, isEmpty);
    // A release-managed autostart is updated.
    File('${state.path}${sep}autostart.json').writeAsStringSync('{"setup": {"exe": "x", "release": "9.8.6"}}');
    await runSetup();
    expect(requests, isNotEmpty);
  }, skip: supported && shell() != null ? false : 'Windows and macOS on Apple Silicon only');
}
