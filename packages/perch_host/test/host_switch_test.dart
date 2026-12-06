// A release host asked to switch to a newer build (switch-when-idle) hands over to the
// launcher it runs under (exit code autostartSwitchExitCode) only when that can work: it
// was started by a launcher that switches, autostart names another build whose launcher
// exists, and that build runs. Otherwise it keeps serving. Temporary folders and a fake
// process runner only.
import 'dart:async';
import 'dart:io';

import 'package:perch_host/src/autostart.dart';
import 'package:perch_host/src/host_switch.dart';
import 'package:test/test.dart';

final native = Platform.isWindows ? AutostartPlatform.windows : AutostartPlatform.macos;
final sep = Platform.pathSeparator;

void main() {
  late Directory state;
  late Autostart autostart;
  late List<List<String>> ran;
  late String oldExe;
  late String newExe;
  late String oldLauncher;

  String exe(String v) {
    final f = File('${state.path}${sep}releases$sep$v${sep}perch_host')..createSync(recursive: true);
    return f.path;
  }

  AutostartSetup setup(String exe) => AutostartSetup(
      platform: native, port: 8787, repo: File(exe).parent.path, dart: '', stateDir: state.path, exe: exe, release: 'x');

  setUp(() async {
    state = Directory.systemTemp.createTempSync('perch_switch_');
    ran = [];
    autostart = Autostart(
        platform: native,
        stateDir: state.path,
        run: (e, a) async => ProcessResult(0, 0, '', ''),
        launchAgentsDir: '${state.path}${sep}LaunchAgents',
        userId: r'PC\me');
    oldExe = exe('1.0.0');
    newExe = exe('1.1.0');
    await autostart.enable(setup(oldExe));
    oldLauncher = autostart.load()!.launcherPath;
    await autostart.enable(setup(newExe));
  });
  tearDown(() {
    try {
      state.deleteSync(recursive: true);
    } catch (_) {}
  });

  HostSwitch hostSwitch({Map<String, String>? env, int code = 0, bool hang = false}) => HostSwitch(
        autostart: autostart,
        runningExe: oldExe,
        environment: env ?? {launcherVariable: oldLauncher},
        versionTimeout: const Duration(milliseconds: 200),
        run: (e, args) async {
          ran.add([e, ...args]);
          if (hang) await Completer<void>().future;
          return ProcessResult(0, code, '1.1.0\n', '');
        },
      );

  test('switches when started by a launcher and the new build runs', () async {
    expect(await hostSwitch().check(), isNull);
    expect(ran, [
      [newExe, '--version']
    ]);
  });

  test('a host not started by a switching launcher stays (it would leave no host)', () async {
    expect(HostSwitch.launcherOf({}), isNull);
    expect(await hostSwitch(env: {}).check(), contains('not started by autostart'));
    expect(ran, isEmpty);
  });

  test('a host the launcher fell back to does not switch again', () async {
    expect(await hostSwitch(env: {launcherVariable: oldLauncher, fellBackVariable: '1'}).check(),
        contains('did not start before'));
  });

  test('a new build that does not run, or is missing, keeps this host serving', () async {
    expect(await hostSwitch(code: 255).check(), contains('does not run'));
    expect(await hostSwitch(hang: true).check(), contains('did not answer'));
    File(newExe).deleteSync();
    expect(await hostSwitch().check(), contains('missing'));
  });

  test('no other build named, or its launcher gone: stays', () async {
    File(autostart.currentLauncher()!).deleteSync();
    expect(await hostSwitch().check(), contains('launcher is missing'));
    await autostart.enable(setup(oldExe));
    expect(await hostSwitch(env: {launcherVariable: autostart.load()!.launcherPath}).check(),
        contains('no other build'));
  });
}
