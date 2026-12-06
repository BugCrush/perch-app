// A host switching to the build `perch_host setup` installed (after `switch-when-idle`).
//
// The host never starts the new build itself (on Windows the scheduled task may still be
// running the old launcher, so `schtasks /Run` would be ignored, and the old launcher
// would read a clean exit as "quit" and leave no host). It exits with
// [autostartSwitchExitCode] instead, and the launcher it runs under runs the current
// launcher in the same window (see autostart.dart). Before it exits it checks that this
// can work: it was started by such a launcher, autostart names another build whose
// launcher exists, and that build runs (`--version`). Otherwise it keeps serving.
import 'dart:async';
import 'dart:io';

import 'autostart.dart';

typedef SwitchRunner = Future<ProcessResult> Function(String executable, List<String> args);

Future<ProcessResult> _run(String executable, List<String> args) => Process.run(executable, args);

class HostSwitch {
  final Autostart autostart;

  /// This host's executable.
  final String runningExe;
  final Map<String, String> environment;
  final SwitchRunner run;
  final Duration versionTimeout;

  HostSwitch({
    required this.autostart,
    required this.runningExe,
    Map<String, String>? environment,
    SwitchRunner? run,
    this.versionTimeout = const Duration(seconds: 20),
  })  : environment = environment ?? Platform.environment,
        run = run ?? _run;

  /// The launcher this host runs under, when that launcher can switch builds (null: the
  /// host was started some other way and cannot switch by itself).
  static String? launcherOf(Map<String, String> env) {
    final l = env[launcherVariable];
    return l == null || l.trim().isEmpty ? null : l;
  }

  bool _same(String a, String b) =>
      autostart.platform == AutostartPlatform.windows || Platform.isMacOS ? a.toLowerCase() == b.toLowerCase() : a == b;

  /// The build autostart names now, when it differs from this one.
  String? get nextExe {
    final exe = autostart.load()?.setup.exe;
    return exe == null || _same(exe, runningExe) ? null : exe;
  }

  /// Null when the host may exit with [autostartSwitchExitCode] now; otherwise why it
  /// stays (it keeps serving).
  Future<String?> check() async {
    final launcher = launcherOf(environment);
    if (launcher == null) return 'this host was not started by autostart\'s launcher';
    if ((environment[fellBackVariable] ?? '').isNotEmpty) {
      return 'the new build did not start before, so this one stays until the next log on';
    }
    final exe = nextExe;
    if (exe == null) return 'autostart names no other build';
    final next = autostart.currentLauncher();
    if (next == null || _same(next, launcher) || !File(next).existsSync()) {
      return 'the new build\'s launcher is missing';
    }
    if (!File(exe).existsSync()) return 'the new build is missing ($exe)';
    try {
      final r = await run(exe, ['--version']).timeout(versionTimeout);
      if (r.exitCode != 0) return 'the new build does not run (exit code ${r.exitCode})';
    } on TimeoutException {
      return 'the new build did not answer --version';
    } catch (e) {
      return 'the new build does not run ($e)';
    }
    return null;
  }
}
