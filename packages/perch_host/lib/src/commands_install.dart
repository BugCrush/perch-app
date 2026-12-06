// The Perch plugin (`/perch` and Perch's hooks; claude_plugin/perch, embedded in
// claude_plugin_files.dart) without a marketplace: `perch_host commands install` writes it into
// `<Claude Code config dir>/skills/perch`, where Claude Code loads a plugin folder by itself in
// every session. The usual way is `/plugin install perch@perch` from the repository's
// marketplace (README); both carry the same files, so only one should be installed. A folder
// already there that is not Perch's is moved aside into `<config dir>/perch-backup/` first and
// put back by `commands uninstall`, which removes exactly what install wrote. The plugin names
// no port: its hooks and menu read the port file `serve` writes into the state folder.
import 'dart:convert';
import 'dart:io';

import 'claude_plugin_files.dart';

/// The folder under `<config dir>/skills` that holds the plugin.
const perchPluginFolder = 'perch';

/// Written beside the plugin's files: marks the folder as Perch's, with the version of the
/// files, and where a folder it replaced was moved.
const perchInstallMarker = '.perch-install.json';

/// A short fingerprint of the embedded plugin: an install from an older host shows as
/// outdated.
String perchPluginVersion() {
  var h = 0x811c9dc5;
  for (final e in claudePluginFiles.entries) {
    for (final c in utf8.encode('${e.key}\n${e.value}\n')) {
      h ^= c;
      h = (h * 0x01000193) & 0xffffffff;
    }
  }
  return h.toRadixString(16).padLeft(8, '0');
}

enum CommandState { installed, notInstalled, outdated, foreign }

class CommandStatus {
  final CommandState state;
  final String path;
  const CommandStatus(this.state, this.path);

  bool get installed => state == CommandState.installed || state == CommandState.outdated;

  String describe() => switch (state) {
        CommandState.installed => 'Installed: the Perch plugin (/perch and the hooks) in $path.',
        CommandState.outdated =>
          'Installed from an older Perch ($path). Run perch_host commands install again for the current menu.',
        CommandState.notInstalled => 'Not installed. Run: perch_host commands install',
        CommandState.foreign => '$path is not Perch\'s; perch_host commands install moves it aside first.',
      };
}

class CommandInstaller {
  final String configDir;

  /// The plugin's files (path → text); the embedded plugin unless a test gives others.
  final Map<String, String> files;
  CommandInstaller({required this.configDir, Map<String, String>? files}) : files = files ?? claudePluginFiles;

  /// `CLAUDE_CONFIG_DIR`, else `~/.claude`.
  factory CommandInstaller.fromEnvironment([Map<String, String>? env]) {
    final e = env ?? Platform.environment;
    final configured = e['CLAUDE_CONFIG_DIR'];
    if (configured != null && configured.trim().isNotEmpty) return CommandInstaller(configDir: configured.trim());
    final home = (Platform.isWindows ? e['USERPROFILE'] : e['HOME']) ?? e['HOME'] ?? '.';
    return CommandInstaller(configDir: '$home${Platform.pathSeparator}.claude');
  }

  String get _sep => Platform.pathSeparator;
  Directory get pluginDir => Directory('$configDir${_sep}skills$_sep$perchPluginFolder');
  Directory get backupDir => Directory('$configDir${_sep}perch-backup');
  File get _marker => File('${pluginDir.path}$_sep$perchInstallMarker');

  Map<String, dynamic>? _readMarker() {
    try {
      final j = jsonDecode(_marker.readAsStringSync());
      if (j is Map && j['perch'] == true) return j.cast<String, dynamic>();
    } catch (_) {}
    return null;
  }

  String _stamp() => DateTime.now().toUtc().toIso8601String().replaceAll(RegExp(r'[^0-9]'), '').substring(0, 14);

  /// Writes the plugin, replacing an earlier Perch install. Returns the folder a folder that
  /// was not Perch's was moved to, if any.
  String? install() {
    final skills = Directory('$configDir${_sep}skills');
    var createdSkills = !skills.existsSync();
    final stamp = _stamp();
    // Folders a killed install left beside the skills folder.
    _deleteLeftovers();
    final present = pluginDir.existsSync();
    final marker = present ? _readMarker() : null;
    final foreign = present && marker == null;
    String? movedAside;
    String? keptBackup;
    if (marker != null) {
      keptBackup = marker['movedAside'] is String ? marker['movedAside'] as String : null;
      createdSkills = marker['createdSkills'] == true;
    }
    if (foreign) movedAside = '${backupDir.path}${_sep}skills-perch-$stamp';
    // Written beside the skills folder first, then swapped in whole: Claude Code never loads
    // half, and a failed write leaves the installed plugin as it was.
    final staging = Directory('$configDir$_sep$_stagingPrefix$stamp');
    try {
      if (staging.existsSync()) staging.deleteSync(recursive: true);
      for (final e in files.entries) {
        final f = File('${staging.path}$_sep${e.key.replaceAll('/', _sep)}');
        f.parent.createSync(recursive: true);
        f.writeAsStringSync(e.value);
      }
      File('${staging.path}$_sep$perchInstallMarker').writeAsStringSync('${const JsonEncoder.withIndent('  ').convert({
            'perch': true,
            'version': perchPluginVersion(),
            'movedAside': ?(movedAside ?? keptBackup),
            if (createdSkills) 'createdSkills': true,
          })}\n');
    } catch (_) {
      _deleteQuietly(staging);
      rethrow;
    }
    // The swap: the folder there moves aside (a folder not Perch's into the backup, an
    // earlier Perch install beside the skills folder), the new one moves in, then the
    // earlier install goes. If the new one cannot move in, the old one moves back.
    String? old;
    if (present) {
      if (foreign) {
        backupDir.createSync(recursive: true);
        old = movedAside;
      } else {
        old = '$configDir$_sep$_oldPrefix$stamp';
      }
      try {
        pluginDir.renameSync(old!);
      } catch (_) {
        _deleteQuietly(staging);
        rethrow;
      }
    }
    try {
      skills.createSync(recursive: true);
      staging.renameSync(pluginDir.path);
    } catch (_) {
      if (old != null) Directory(old).renameSync(pluginDir.path);
      _deleteQuietly(staging);
      rethrow;
    }
    if (old != null && !foreign) _deleteQuietly(Directory(old));
    return movedAside;
  }

  static const _stagingPrefix = '.perch-staging-';
  static const _oldPrefix = '.perch-old-';

  void _deleteQuietly(Directory d) {
    try {
      if (d.existsSync()) d.deleteSync(recursive: true);
    } catch (_) {}
  }

  void _deleteLeftovers() {
    final c = Directory(configDir);
    if (!c.existsSync()) return;
    for (final e in c.listSync()) {
      final name = e.path.split(RegExp(r'[\\/]')).last;
      if (e is Directory && (name.startsWith(_stagingPrefix) || name.startsWith(_oldPrefix))) _deleteQuietly(e);
    }
  }

  /// Removes the plugin and puts back the folder install moved aside. A folder that is not
  /// Perch's is left alone (returns false).
  bool uninstall() {
    if (!pluginDir.existsSync()) return true;
    final marker = _readMarker();
    if (marker == null) return false;
    final aside = marker['movedAside'] is String ? marker['movedAside'] as String : null;
    pluginDir.deleteSync(recursive: true);
    if (aside != null && Directory(aside).existsSync()) {
      Directory(aside).renameSync(pluginDir.path);
      try {
        if (backupDir.listSync().isEmpty) backupDir.deleteSync();
      } catch (_) {}
    }
    final skills = Directory('$configDir${_sep}skills');
    try {
      if (marker['createdSkills'] == true && skills.existsSync() && skills.listSync().isEmpty) skills.deleteSync();
    } catch (_) {}
    return true;
  }

  CommandStatus status() {
    final path = pluginDir.path;
    if (!pluginDir.existsSync()) return CommandStatus(CommandState.notInstalled, path);
    final marker = _readMarker();
    if (marker == null) return CommandStatus(CommandState.foreign, path);
    if (marker['version'] != perchPluginVersion()) return CommandStatus(CommandState.outdated, path);
    return CommandStatus(CommandState.installed, path);
  }
}
