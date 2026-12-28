// Whether Perch still understands the installed Claude Code. A Claude Code update can
// change its dialogs or its output; Perch then says so loudly instead of silently
// failing to answer.
//
// A version newer than every checked one is `untested` until Perch has judged it: its
// release notes are read for lines about what Perch relies on, real use on this machine
// counts as evidence (a question, a permission request and a plan answered in a terminal
// make it checked), and the optional self-test (self_test.dart) can check it at once.
import 'dart:async';
import 'dart:convert';

import 'package:perch_protocol/perch_protocol.dart';

import 'release_notes.dart';
import 'version_store.dart';

/// Claude Code versions this Perch build was checked against (update with each check).
const checkedClaudeVersions = ['2.1.323', '2.1.325', '2.1.326', '2.1.327', '2.1.328', '2.1.329', '2.1.330', '2.1.331', '2.1.332', '2.1.333', '2.1.334', '2.1.335', '2.1.336', '2.1.337', '2.1.358'];

/// Compares dotted versions; negative when a < b. Each part counts by its leading digits
/// (`333-beta` is 333; a part without any is 0).
int compareVersions(String a, String b) {
  final pa = a.split('.').map(_versionPart).toList();
  final pb = b.split('.').map(_versionPart).toList();
  final n = pa.length > pb.length ? pa.length : pb.length;
  for (var i = 0; i < n; i++) {
    final d = (i < pa.length ? pa[i] : 0) - (i < pb.length ? pb[i] : 0);
    if (d != 0) return d;
  }
  return 0;
}

int _versionPart(String part) => int.tryParse(RegExp(r'^\s*(\d+)').firstMatch(part)?.group(1) ?? '') ?? 0;

String _newest(Iterable<String> versions) => versions.reduce((a, b) => compareVersions(a, b) >= 0 ? a : b);

/// The newest version in the built-in list.
String get newestCheckedClaudeVersion => _newest(checkedClaudeVersions);

/// Lines of the screen kept as evidence (the bottom, where Claude Code draws its dialogs).
const evidenceScreenLines = 15;

class CompatibilityTracker {
  /// What this machine learned about versions (memory only unless loaded from the state).
  final VersionStore store;
  final ReleaseNotesScanner? _scanner;
  final DateTime Function() _clock;

  CompatibilityTracker({VersionStore? store, ReleaseNotesScanner? releaseNotes, DateTime Function()? clock})
      : store = store ?? VersionStore.memory(),
        _scanner = releaseNotes,
        _clock = clock ?? DateTime.now;

  String? _version;

  /// When this host first read [_version] as installed: a session started since runs it.
  int? _versionSinceMs;

  /// When the last read of the installed version that completed was started: a session
  /// started later may run a newer binary (Claude Code updated itself) until a read started
  /// after it completes.
  int? _confirmedMs;
  DateTime? _readStartedAt;

  /// Drift seen in this run, per Claude Code version (the session's own version).
  final Map<String, Compatibility> _drifts = {};
  static const _unknown = '';
  Future<String?> Function()? _reader;
  DateTime? _lastReadAt;
  Future<void>? _reading;
  ReleaseNotesFindings? _notes;
  String? _notesFor;
  Future<void>? _scanning;
  bool _selfTestRunning = false;
  String? _selfTestUnsupported;
  final _changes = StreamController<Compatibility>.broadcast();

  /// Each new status.
  Stream<Compatibility> get changes => _changes.stream;

  String? get version => _version;

  /// The newest version known to work: the built-in list and the versions verified here.
  String get newestChecked => _newest([...checkedClaudeVersions, ...store.verified]);

  /// Whether [v] is newer than every checked version.
  bool isUntested(String? v) => v != null && compareVersions(v, newestChecked) > 0;

  bool get untested => isUntested(_version);

  SelfTestStatus get selfTestStatus {
    final v = _version;
    final rec = v == null ? null : store.selfTests[v];
    final enabled = store.selfTestNewVersions;
    if (_selfTestRunning) return SelfTestStatus(enabled: enabled, state: SelfTestState.running, version: v);
    if (rec != null) {
      return SelfTestStatus(
          enabled: enabled,
          state: rec.passed ? SelfTestState.passed : SelfTestState.failed,
          version: v,
          reason: rec.reason,
          atMs: rec.atMs);
    }
    final why = _selfTestUnsupported;
    if (why != null) return SelfTestStatus(enabled: enabled, state: SelfTestState.unsupported, reason: why);
    return SelfTestStatus(enabled: enabled);
  }

  Compatibility get current {
    final v = _version;
    final open = untested;
    final notes = open && _notesFor == '$v@$newestChecked' ? _notes : null;
    final working = open && v != null ? (store.working(v).toList()..sort()) : const <String>[];
    // A drift seen in a session whose version is not known shows too (in this run only;
    // never stored or notified under the installed version).
    final d = _drifts[v ?? _unknown] ?? _drifts[_unknown];
    return Compatibility(
      status: d != null ? CompatibilityStatus.drifted : (open ? CompatibilityStatus.untested : CompatibilityStatus.ok),
      claudeVersion: v,
      reason: d?.reason,
      evidence: d?.evidence,
      releaseNotes: notes,
      seenWorking: working,
      selfTest: selfTestStatus,
    );
  }

  /// The installed Claude Code version (null: unknown, nothing changes). The status shows
  /// what is known about that version: a drift seen on it (in this run, or stored by an
  /// earlier one), and, when it is unchecked, its release notes (read now).
  void setVersion(String? version) {
    final now = _clock().millisecondsSinceEpoch;
    _setVersion(version, readAtMs: now, sinceMs: now);
  }

  /// [version] as read by a read started at [readAtMs]; a new version counts for sessions
  /// started from [sinceMs] on.
  void _setVersion(String? version, {required int readAtMs, required int sinceMs}) {
    if (version == null) return;
    if (_confirmedMs == null || readAtMs > _confirmedMs!) _confirmedMs = readAtMs;
    if (version == _version) return;
    final before = current;
    _version = version;
    _versionSinceMs = sinceMs;
    _restoreDrift(version);
    _announce(before);
    if (untested) unawaited(refreshReleaseNotes());
  }

  /// The version a session started at [startedAtMs] runs, judged by time alone: the
  /// installed one when the session started after this host read it, else unknown (it may
  /// still run the binary from before an update). A session started after the last read
  /// is unknown too until a read started after it completes ([sessionStarted] asks for one):
  /// Claude Code may have updated itself meanwhile.
  String? versionAt(int startedAtMs) {
    final since = _versionSinceMs;
    if (since == null || startedAtMs < since) return null;
    final confirmed = _confirmedMs;
    if (_reader != null && (confirmed == null || startedAtMs > confirmed)) return null;
    return _version;
  }

  /// A session reported running [version]: one newer than the installed version known here
  /// means Claude Code updated itself; read the version again.
  void sawVersion(String? version) {
    if (version == null || version.isEmpty) return;
    final v = _version;
    if (v != null && compareVersions(version, v) <= 0) return;
    // At once the first time this version is seen; then at most once a minute (a session
    // whose binary is not the one `claude --version` runs must not cause a read per event).
    unawaited(refreshVersion(force: _sawNewer.add(version)));
  }

  final Set<String> _sawNewer = {};

  /// A new session started (at [startedAtMs], when known): it runs whatever is installed
  /// now, so read the version again. A read already running that started before now does
  /// not count: one more follows it (sessions starting together share it). A new version
  /// that read finds counts for this session too when it started at most
  /// [startedWithRead] before the call (an older one may still run the binary from before).
  Future<void> sessionStarted([int? startedAtMs]) async {
    final at = _clock();
    final earliest = at.subtract(startedWithRead).millisecondsSinceEpoch;
    final from = startedAtMs == null || startedAtMs > at.millisecondsSinceEpoch
        ? at.millisecondsSinceEpoch
        : (startedAtMs < earliest ? earliest : startedAtMs);
    final running = _reading;
    final startedAt = _readStartedAt;
    if (running != null && startedAt != null && !startedAt.isBefore(at)) return running;
    if (running != null) await running;
    final again = _reading;
    if (again != null && !_readStartedAt!.isBefore(at)) return again;
    if (again != null) await again;
    final read = _reader;
    if (read == null) return;
    return _readNow(read, sinceMs: from);
  }

  /// See [sessionStarted].
  static const startedWithRead = Duration(seconds: 5);

  /// Reads the installed version now, unless it was read less than [minGap] ago (or
  /// [force]). Needs [watchVersion]'s reader.
  Future<void> refreshVersion({bool force = false, Duration minGap = const Duration(minutes: 1)}) {
    final running = _reading;
    if (running != null) return running;
    final read = _reader;
    if (read == null) return Future.value();
    final last = _lastReadAt;
    if (!force && last != null && _clock().difference(last) < minGap) return Future.value();
    return _readNow(read);
  }

  Future<void> _readNow(Future<String?> Function() read, {int? sinceMs}) {
    final startedAt = _lastReadAt = _readStartedAt = _clock();
    final f = () async {
      try {
        final readAtMs = startedAt.millisecondsSinceEpoch;
        _setVersion(await read(), readAtMs: readAtMs, sinceMs: sinceMs ?? readAtMs);
        await refreshReleaseNotes();
      } catch (_) {}
    }();
    _reading = f.whenComplete(() => _reading = null);
    return _reading!;
  }

  /// A drift stored for [version] by an earlier run (or a failed self-test) shows again.
  void _restoreDrift(String version) {
    if (_drifts.containsKey(version)) return;
    final rec = store.driftDetails[version];
    final test = store.selfTests[version];
    String? reason;
    String? evidence;
    if (rec != null) {
      reason = rec.reason;
      evidence = rec.evidence;
    } else if (test != null && !test.passed) {
      reason = 'The self-test of Claude Code $version failed: ${test.reason ?? 'unknown reason'}';
      evidence = 'Claude Code: $version';
    } else if (store.drifted.contains(version)) {
      reason = 'An earlier run of Perch saw Claude Code $version change (it kept no details). '
          'A passing self-test clears this.';
      evidence = 'Claude Code: $version';
    }
    if (reason == null) return;
    _drifts[version] =
        Compatibility(status: CompatibilityStatus.drifted, claudeVersion: version, reason: reason, evidence: evidence);
  }

  /// Reads the release notes for the installed version unless they were read already.
  Future<void> refreshReleaseNotes() {
    final running = _scanning;
    if (running != null) return running;
    final scanner = _scanner;
    final v = _version;
    if (scanner == null || v == null || !untested) return Future.value();
    final from = newestChecked;
    final key = '$v@$from';
    if (_notesFor == key && (_notes?.checked ?? false)) return Future.value();
    final f = () async {
      try {
        final found = await scanner.scan(installed: v, newestChecked: from);
        if (_version != v || newestChecked != from) return;
        final before = current;
        _notes = found;
        _notesFor = key;
        _announce(before);
      } catch (_) {}
    }();
    _scanning = f.whenComplete(() => _scanning = null);
    return _scanning!;
  }

  /// Completes when no release-notes read is running (tests).
  Future<void> get releaseNotesDone => _scanning ?? Future.value();

  /// A real interaction of [kind] (see [WorkingKinds]) worked in a session running
  /// [version] (null: the installed version; a session of unknown version is no evidence,
  /// and its callers pass nothing here). When the required kinds have all worked on a
  /// version and no drift was seen on it, that version is checked.
  void recordWorking(String kind, {String? version}) {
    final v = version ?? _version;
    if (v == null || !isUntested(v) || _drifts.containsKey(v) || store.drifted.contains(v)) return;
    sawVersion(v);
    final before = current;
    if (!store.addWorking(v, kind)) return;
    final seen = store.working(v);
    if (WorkingKinds.required.every(seen.contains)) _verify(v);
    _announce(before);
    // A newer version checked: the installed one's notes start after it now.
    if (untested && _notesFor != null && _notesFor != '$_version@$newestChecked') unawaited(refreshReleaseNotes());
  }

  void _verify(String v) {
    store.verified.add(v);
    store.save();
  }

  /// Raises `drifted` for [version] (the version the session runs; null: the installed one)
  /// with [reason] and the evidence. The first drift on a version stays; with [persist]
  /// (confirmed drift: a screen seen twice, unreadable transcript lines, a request Claude
  /// Code sent) it is stored and shown again after a restart, until a self-test passes.
  ///
  /// [ofSession]: [version] is a session's own version, and null means that version is not
  /// known (an old session may still run the binary from before an update): the drift is
  /// then kept apart, never stored or notified under the installed version.
  void drift(
      {required String reason,
      required String session,
      required String expected,
      String? screen,
      String? version,
      bool ofSession = false,
      bool persist = true}) {
    final v = ofSession ? version : (version ?? _version);
    final lines = (screen ?? '').replaceAll('\r', '').split('\n').where((l) => l.trim().isNotEmpty).toList();
    final shown = lines.length > evidenceScreenLines ? lines.sublist(lines.length - evidenceScreenLines) : lines;
    final evidence = StringBuffer()
      ..writeln('Session: $session')
      ..writeln('Expected: $expected')
      ..writeln('Claude Code: ${v ?? 'unknown'}');
    if (shown.isNotEmpty) {
      evidence.writeln('Screen (last ${shown.length} lines):');
      for (final l in shown) {
        evidence.writeln(l);
      }
    }
    _raise(v, reason, evidence.toString().trimRight(), persist: persist);
  }

  void _raise(String? v, String reason, String evidence, {required bool persist}) {
    if (_drifts.containsKey(v ?? _unknown)) return;
    final before = current;
    if (v == null) {
      // The version is not known yet: shown until it is (nothing to file it under).
      _drifts[_unknown] = Compatibility(status: CompatibilityStatus.drifted, reason: reason, evidence: evidence);
      _announce(before);
      return;
    }
    if (persist) {
      store.drifted.add(v);
      store.driftDetails[v] = DriftRecord(reason: reason, evidence: evidence, atMs: _clock().millisecondsSinceEpoch);
      store.save();
    }
    _drifts[v] = Compatibility(status: CompatibilityStatus.drifted, claudeVersion: v, reason: reason, evidence: evidence);
    _announce(before);
    sawVersion(v);
  }

  /// Whether a drift was seen on [version] itself (null: the installed one; with [ofSession], a
  /// session's own version, null: not known, see [drift]).
  bool driftedOn(String? version, {bool ofSession = false}) {
    final v = ofSession ? version : (version ?? _version);
    return _drifts.containsKey(v ?? _unknown);
  }

  // ------------------------------------------------------------ self-test

  void setSelfTestEnabled(bool enabled) {
    if (store.selfTestNewVersions == enabled) return;
    final before = current;
    store
      ..selfTestNewVersions = enabled
      ..save();
    _announce(before);
  }

  /// This machine cannot run the self-test ([reason] says why); null clears it.
  void selfTestUnsupported(String? reason) {
    final before = current;
    _selfTestUnsupported = reason;
    _announce(before);
  }

  void selfTestStarted() {
    final before = current;
    _selfTestRunning = true;
    store
      ..lastSelfTestAtMs = _clock().millisecondsSinceEpoch
      ..save();
    _announce(before);
  }

  /// The self-test ended before it ran (the version could not be read).
  void selfTestStopped() {
    final before = current;
    _selfTestRunning = false;
    _announce(before);
  }

  /// The self-test for [version] ended. Passed: the version is checked. Failed: drift, with
  /// the self-test's [evidence].
  void selfTestFinished({required String version, required bool passed, String? reason, String? evidence}) {
    final before = current;
    _selfTestRunning = false;
    store.selfTests[version] = SelfTestRecord(passed: passed, reason: reason, atMs: _clock().millisecondsSinceEpoch);
    store.save();
    if (passed) {
      // A clean self-test outweighs an earlier drift on the same version (and one seen in a
      // session of unknown version, when this is the installed one).
      _drifts.remove(version);
      if (version == _version) _drifts.remove(_unknown);
      store.drifted.remove(version);
      store.driftDetails.remove(version);
      store.driftNotified.remove(version);
      _verify(version);
      _announce(before);
      return;
    }
    _announce(before);
    _raise(version, 'The self-test of Claude Code $version failed: ${reason ?? 'unknown reason'}',
        [if (evidence != null && evidence.isNotEmpty) evidence, 'Claude Code: $version'].join('\n'),
        persist: true);
  }

  void _announce(Compatibility before) {
    final now = current;
    if (jsonEncode(now.toJson()) == jsonEncode(before.toJson())) return;
    if (!_changes.isClosed) _changes.add(now);
  }

  /// Reads the version now and then every [every] (the host passes 30 minutes), and again
  /// when a session starts ([sessionStarted]) or reports a newer version ([sawVersion]).
  /// Release notes that could not be read are tried again on each read.
  Timer watchVersion(Future<String?> Function() read, {Duration every = const Duration(minutes: 30)}) {
    _reader = read;
    unawaited(refreshVersion(force: true));
    return Timer.periodic(every, (_) => refreshVersion(force: true));
  }

  Future<void> close() => _changes.close();
}
