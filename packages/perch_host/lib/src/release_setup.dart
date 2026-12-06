// `perch_host setup`: the host's half of the Perch plugin's setup step. The plugin's
// SessionStart hook (claude_plugin/perch/hooks/perch-setup.sh) downloads the release build
// for this machine into `<state>/releases/<version>/`, checks its SHA-256 and runs this from
// there. It:
//   - leaves a machine alone whose autostart runs a host built from the repo (a developer);
//   - turns autostart on (or moves it) to this build: the Windows scheduled task / macOS
//     LaunchAgent run it at every log on;
//   - starts it now when no host listens on the port, or asks the running host to restart
//     into it once it is idle (no card open, nothing being typed; `switch-when-idle`), or,
//     for a host too old to be asked (on Windows: one that does not say `switches`), leaves
//     the switch to the next log on; a host of another version still running when
//     autostart already names this build (an earlier run cut short) is asked too;
//   - keeps this release, the one before it (rollback) and any a host may still run from
//     (named by a launcher not yet deleted), deletes older ones;
//   - marks the release installed, so the plugin does not download it again.
import 'dart:convert';
import 'dart:io';

import 'autostart.dart';

/// The autostart title (and Windows task name) for a first release install: `Perch host`,
/// or `PERCH_AUTOSTART_TITLE`; a host with its own state folder (`PERCH_STATE_DIR`, a test
/// or second host) gets `Perch host (test)`, so it never takes over the main host's task.
String releaseAutostartTitle(Map<String, String> env) {
  final own = env['PERCH_AUTOSTART_TITLE'];
  if (own != null && own.trim().isNotEmpty) return own.trim();
  return (env['PERCH_STATE_DIR'] ?? '').isNotEmpty ? '$defaultAutostartTitle (test)' : defaultAutostartTitle;
}

/// Whether [exe] is a release build the plugin installed (`<state>/releases/<version>/…`):
/// only such a host restarts into a newer one by itself.
bool isReleaseBuild(String exe, String stateDir) {
  String norm(String x) => x.replaceAll(r'\', '/').toLowerCase();
  return norm(exe).startsWith('${norm(stateDir)}/releases/');
}

/// Written into `<state>/releases/<version>/` once that release is set up.
const releaseInstalledMarker = 'installed';

enum SetupOutcome { started, switching, atNextLogin, current, developer, failed }

class SetupResult {
  final SetupOutcome outcome;
  final List<String> lines;
  SetupResult(this.outcome, this.lines);
}

class ReleaseSetup {
  final Autostart autostart;

  /// The downloaded host (`<state>/releases/<version>/perch_host[.exe]`).
  final String exe;
  final String version;
  final int defaultPort;
  final Map<String, String> environment;

  /// Whether a host listens on the port.
  final Future<bool> Function(int port) listening;

  /// Asks the host on the port (`/control?action=…`); null when it did not answer OK.
  final Future<String?> Function(int port, String action) control;

  /// What the host on the port says about itself (`/local/perch/status`: `version`,
  /// `switches`); null when it does not answer.
  final Future<Map<String, Object?>?> Function(int port) status;

  /// macOS, right before the host on the port is asked to switch: records its pid and
  /// terminal, so the new host can close the window an older host leaves behind
  /// (old_host_window.dart). Null: nothing is recorded.
  final Future<void> Function(int port)? beforeSwitch;

  ReleaseSetup({
    required this.autostart,
    required this.exe,
    required this.version,
    required this.listening,
    required this.control,
    required this.status,
    this.beforeSwitch,
    this.defaultPort = 8787,
    Map<String, String>? environment,
  }) : environment = environment ?? Platform.environment;

  String get _sep => Platform.pathSeparator;
  String get releasesDir => '${autostart.stateDir}${_sep}releases';
  String get releaseDir => File(exe).parent.path;

  void _markInstalled(String how) {
    try {
      File('$releaseDir$_sep$releaseInstalledMarker').writeAsStringSync('$how\n');
    } catch (_) {}
  }

  /// Deletes releases other than [keep] (one that is running cannot go on Windows; it goes
  /// next time).
  void _prune(Set<String> keep) {
    final d = Directory(releasesDir);
    if (!d.existsSync()) return;
    for (final e in d.listSync()) {
      final name = e.path.split(RegExp(r'[\\/]')).last;
      if (e is! Directory || keep.contains(name) || name.startsWith('.')) continue;
      try {
        e.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  Future<SetupResult> run() async {
    final old = autostart.load();
    if (old != null && old.setup.release == null) {
      _markInstalled('developer');
      return SetupResult(SetupOutcome.developer, [
        'This machine runs Perch from its repo (autostart built from ${old.setup.repo}); '
            'the plugin leaves that host alone. Update it with perch_host autostart update.',
      ]);
    }
    final port = old?.setup.port ?? defaultPort;
    final board = '$releaseDir${_sep}board';
    final setup = AutostartSetup(
      platform: autostart.platform,
      port: port,
      repo: releaseDir,
      dart: '',
      stateDir: autostart.stateDir,
      title: old?.setup.title ?? releaseAutostartTitle(environment),
      env: {
        for (final k in autostartCarriedVariables)
          if ((environment[k] ?? '').isNotEmpty) k: environment[k]!,
      },
      exe: exe,
      commit: 'v$version',
      board: File('$board${_sep}index.html').existsSync() ? board : null,
      release: version,
    );
    final same = old != null && old.setup.release == version && old.setup.exe == exe;
    if (!same) {
      try {
        await autostart.enable(setup);
      } on AutostartError catch (e) {
        return SetupResult(SetupOutcome.failed, ['Could not turn on autostart for Perch $version: ${e.message}']);
      }
    }
    // Also the release a host may still run from: a launcher kept for it names its build
    // (two releases installed before the host switched).
    _prune({version, ?old?.setup.release, for (final h in autostart.launcherHosts()) ?_releaseOf(h)});
    _markInstalled('release');
    final running = await listening(port);
    if (!running) {
      final ok = await autostart.startNow();
      return SetupResult(ok ? SetupOutcome.started : SetupOutcome.atNextLogin, [
        ok
            ? 'Perch host $version installed and started (it also starts at every log on).'
            : 'Perch host $version installed; it starts at the next log on (starting it now failed).',
        'Open /perch in Claude Code to pair your phone.',
      ]);
    }
    final st = await status(port);
    final runningVersion = st?['version'];
    // Autostart named this build already: done when it is the one running (a run cut short
    // after `enable` left an older host running and no switch asked for).
    if (same && (st == null || runningVersion == version)) {
      return SetupResult(SetupOutcome.current, ['Perch host $version is installed and running.']);
    }
    // On Windows only a host that says it switches by itself is asked: an older one started
    // the task while its launcher still ran (ignored) and then quit, leaving no host.
    final ask = autostart.platform == AutostartPlatform.macos || st?['switches'] == true;
    if (ask && autostart.platform == AutostartPlatform.macos) {
      try {
        await beforeSwitch?.call(port);
      } catch (_) {}
    }
    final told = ask ? await control(port, 'switch-when-idle') : null;
    if (told != null) {
      return SetupResult(SetupOutcome.switching, [
        'Perch host $version installed. The host running now restarts into it as soon as it is idle '
            '(no card open, nothing being typed).',
      ]);
    }
    return SetupResult(SetupOutcome.atNextLogin, [
      'Perch host $version installed. The host running on port $port'
          '${runningVersion is String ? ' (Perch $runningVersion)' : ''} changes to it at the next log on.',
    ]);
  }

  /// The release folder name of [exe] when it is a release build in this state folder.
  String? _releaseOf(String exe) {
    if (!isReleaseBuild(exe, autostart.stateDir)) return null;
    final rest = exe.replaceAll(r'\', '/').substring('${autostart.stateDir.replaceAll(r'\', '/')}/releases/'.length);
    final name = rest.split('/').first;
    return name.isEmpty ? null : name;
  }
}

/// `/local/perch/status` of the host on [port] (on this machine), or null.
Future<Map<String, Object?>?> runningHostStatus(int port) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
  try {
    final req = await client.getUrl(Uri.parse('http://127.0.0.1:$port/local/perch/status'));
    req.headers.set('x-perch-menu', '1');
    final res = await req.close().timeout(const Duration(seconds: 10));
    if (res.statusCode != 200) {
      await res.drain<void>();
      return null;
    }
    final body = await utf8.decodeStream(res).timeout(const Duration(seconds: 10));
    final j = jsonDecode(body);
    return j is Map ? j.cast<String, Object?>() : null;
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}
