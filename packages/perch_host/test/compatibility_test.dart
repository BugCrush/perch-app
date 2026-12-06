import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:perch_host/src/compatibility.dart';
import 'package:perch_host/src/release_notes.dart';
import 'package:perch_host/src/version_store.dart';
import 'package:perch_protocol/perch_protocol.dart';
import 'package:test/test.dart';

void main() {
  test('version_comparison', () {
    expect(compareVersions('2.1.323', '2.1.323'), 0);
    expect(compareVersions('2.1.326', '2.1.323'), greaterThan(0));
    expect(compareVersions('2.2.0', '2.1.999'), greaterThan(0));
    expect(compareVersions('2.1.9', '2.1.10'), lessThan(0));
    expect(compareVersions('3.0', '2.9.9'), greaterThan(0));
    expect(newestCheckedClaudeVersion, checkedClaudeVersions.reduce((a, b) => compareVersions(a, b) >= 0 ? a : b));
    expect(checkedClaudeVersions, contains('2.1.323'));
  });

  test('a_version_part_with_a_suffix_counts_its_leading_digits', () {
    // Before: `333-beta` was not a number and counted as 0, older than every checked one.
    expect(compareVersions('2.1.343-beta', '2.1.332'), greaterThan(0));
    expect(compareVersions('2.1.343-beta', '2.1.343'), 0);
    expect(compareVersions('2.1.343 (Claude Code)', '2.1.344'), lessThan(0));
    expect(compareVersions('2.x.1', '2.0.1'), 0);
  });

  test('status_follows_the_installed_version', () {
    final t = CompatibilityTracker();
    expect(t.current.status, CompatibilityStatus.ok);
    t.setVersion('2.1.323');
    expect(t.current.status, CompatibilityStatus.ok);
    expect(t.current.claudeVersion, '2.1.323');
    t.setVersion('2.1.322');
    expect(t.current.status, CompatibilityStatus.ok);
    t.setVersion('2.1.340');
    expect(t.current.status, CompatibilityStatus.untested);
    t.setVersion(null); // could not run claude --version: keep what is known
    expect(t.current.status, CompatibilityStatus.untested);
  });

  test('drift_is_raised_once_and_cleared_when_the_version_changes', () async {
    final t = CompatibilityTracker()..setVersion('2.1.323');
    final changes = <Compatibility>[];
    final sub = t.changes.listen(changes.add);
    t.drift(reason: 'Claude Code shows a dialog Perch cannot recognise.', session: 'work (abc)', expected: 'a question', screen: 'line 1\n> 1. Maybe\n');
    t.drift(reason: 'Another reason', session: 's', expected: 'e');
    await Future<void>.delayed(Duration.zero);
    expect(t.current.status, CompatibilityStatus.drifted);
    expect(t.current.reason, 'Claude Code shows a dialog Perch cannot recognise.');
    expect(t.current.evidence, contains('Session: work (abc)'));
    expect(t.current.evidence, contains('Expected: a question'));
    expect(t.current.evidence, contains('Claude Code: 2.1.323'));
    expect(t.current.evidence, contains('> 1. Maybe'));
    expect(changes, hasLength(1));

    t.setVersion('2.1.323'); // same version: still drifted
    expect(t.current.status, CompatibilityStatus.drifted);
    t.setVersion('2.1.344');
    await Future<void>.delayed(Duration.zero);
    expect(t.current.status, CompatibilityStatus.untested);
    expect(changes.last.status, CompatibilityStatus.untested);
    await sub.cancel();
  });

  test('evidence_keeps_the_bottom_of_the_screen', () {
    final t = CompatibilityTracker()..setVersion('2.1.323');
    final screen = [for (var i = 1; i <= 40; i++) 'row $i'].join('\n');
    t.drift(reason: 'r', session: 's', expected: 'e', screen: screen);
    expect(t.current.evidence, contains('row 40'));
    expect(t.current.evidence, isNot(contains('row 10\n')));
  });

  test('the_version_is_read_again_on_a_timer', () async {
    var v = '2.1.323';
    final t = CompatibilityTracker();
    final timer = t.watchVersion(() async => v, every: const Duration(milliseconds: 20));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(t.current.claudeVersion, '2.1.323');
    v = '2.1.400';
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(t.current.status, CompatibilityStatus.untested);
    timer.cancel();
  });

  group('the version each session runs', () {
    test('evidence_counts_for_the_version_the_session_runs_not_the_installed_one', () {
      final t = CompatibilityTracker()..setVersion('2.1.340');
      // An old session still on the previous binary.
      t.recordWorking(WorkingKinds.question, version: '2.1.339');
      expect(t.store.working('2.1.340'), isEmpty);
      expect(t.store.working('2.1.339'), {'question'});
      t.recordWorking(WorkingKinds.question, version: '2.1.340');
      expect(t.current.seenWorking, ['question']);
    });

    test('a_session_counts_as_the_installed_version_only_when_it_started_after_that_version_was_seen', () {
      var now = DateTime.fromMillisecondsSinceEpoch(1000000);
      final t = CompatibilityTracker(clock: () => now)..setVersion('2.1.340');
      expect(t.versionAt(999999), isNull); // running before: could be the old binary
      expect(t.versionAt(1000000), '2.1.340');
      now = now.add(const Duration(hours: 1));
      t.setVersion('2.1.341');
      expect(t.versionAt(1000000 + 60000), isNull);
      expect(t.versionAt(now.millisecondsSinceEpoch + 5), '2.1.341');
    });

    test('a_drift_on_a_newer_version_than_the_one_read_is_filed_under_it_and_survives_the_next_read', () async {
      var installed = '2.1.340';
      var reads = 0;
      final t = CompatibilityTracker();
      final timer = t.watchVersion(() async {
        reads++;
        return installed;
      }, every: const Duration(hours: 1));
      addTearDown(timer.cancel);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(t.version, '2.1.340');
      final before = reads;
      // Claude Code updated itself; a new session on 2.1.341 shows something unreadable
      // before Perch read the version again.
      installed = '2.1.341';
      t.drift(reason: 'Claude Code shows a dialog Perch cannot recognise.', session: 's', expected: 'e', version: '2.1.341');
      expect(t.store.drifted, contains('2.1.341'));
      expect(t.store.drifted, isNot(contains('2.1.340')));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(reads, greaterThan(before)); // a newer version than known: read it again
      expect(t.version, '2.1.341');
      expect(t.current.status, CompatibilityStatus.drifted);
      expect(t.current.reason, contains('cannot recognise'));
      expect(t.current.evidence, contains('Claude Code: 2.1.341'));
    });

    test('a_drift_from_an_old_session_does_not_mark_the_new_version', () {
      final t = CompatibilityTracker()..setVersion('2.1.341');
      t.drift(reason: 'r', session: 's', expected: 'e', version: '2.1.340');
      expect(t.current.status, CompatibilityStatus.untested);
      expect(t.store.drifted, {'2.1.340'});
      t.recordWorking(WorkingKinds.plan, version: '2.1.341');
      expect(t.current.seenWorking, ['plan']);
    });

    test('a_session_started_right_after_an_update_runs_the_new_version', () async {
      // Before: a session start read the version at most once a minute, so a session
      // started just after Claude Code updated itself was credited to the old version.
      var now = DateTime.fromMillisecondsSinceEpoch(1000000);
      var installed = '2.1.340';
      var reads = 0;
      final t = CompatibilityTracker(clock: () => now);
      final timer = t.watchVersion(() async {
        reads++;
        return installed;
      }, every: const Duration(hours: 1));
      addTearDown(timer.cancel);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(reads, 1);
      installed = '2.1.341';
      now = now.add(const Duration(seconds: 10));
      final started = now.millisecondsSinceEpoch;
      // Until a read started after the session completes, its version is not known.
      expect(t.versionAt(started), isNull);
      now = now.add(const Duration(milliseconds: 5));
      await t.sessionStarted(started);
      expect(reads, 2);
      expect(t.versionAt(started), '2.1.341');
      // A session that started long before that read may still run the old binary.
      expect(t.versionAt(started - 60000), isNull);
    });

    test('sessions_starting_together_cause_one_read_after_them', () async {
      var now = DateTime.fromMillisecondsSinceEpoch(1000000);
      var reads = 0;
      var gate = Completer<void>()..complete();
      final t = CompatibilityTracker(clock: () => now);
      final timer = t.watchVersion(() async {
        reads++;
        await gate.future;
        return '2.1.340';
      }, every: const Duration(hours: 1));
      addTearDown(timer.cancel);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(reads, 1);
      // A read is running (started before these sessions): one more read follows it.
      gate = Completer<void>();
      final running = t.refreshVersion(force: true);
      now = now.add(const Duration(seconds: 1));
      final started = now.millisecondsSinceEpoch;
      final all = [t.sessionStarted(started), t.sessionStarted(started), t.sessionStarted(started)];
      gate.complete();
      await running;
      await Future.wait(all);
      expect(reads, 3);
      expect(t.versionAt(started), '2.1.340');
    });
  });

  group('drift that lasts', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('perch_drift_'));
    tearDown(() {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    });

    test('a_drift_not_to_be_kept_shows_now_but_is_not_stored', () {
      final t = CompatibilityTracker(store: VersionStore.load(tmp.path))..setVersion('2.1.340');
      t.drift(reason: 'A Claude Code hook arrived without the fields Perch needs.', session: 's', expected: 'e', persist: false);
      expect(t.current.status, CompatibilityStatus.drifted);
      t.recordWorking(WorkingKinds.question);
      expect(t.current.seenWorking, isEmpty); // not while it shows
      final again = CompatibilityTracker(store: VersionStore.load(tmp.path))..setVersion('2.1.340');
      expect(again.current.status, CompatibilityStatus.untested);
      expect(again.store.drifted, isEmpty);
    });

    test('a_confirmed_drift_is_raised_again_after_a_restart_with_what_was_seen', () {
      CompatibilityTracker(store: VersionStore.load(tmp.path))
        ..setVersion('2.1.340')
        ..drift(reason: 'Claude Code shows a dialog Perch cannot recognise.', session: 'work (abc)', expected: 'a question', screen: '> 1. Maybe');
      final again = CompatibilityTracker(store: VersionStore.load(tmp.path))..setVersion('2.1.340');
      expect(again.current.status, CompatibilityStatus.drifted);
      expect(again.current.reason, contains('cannot recognise'));
      expect(again.current.evidence, contains('> 1. Maybe'));
      // Another version is not affected.
      final other = CompatibilityTracker(store: VersionStore.load(tmp.path))..setVersion('2.1.341');
      expect(other.current.status, CompatibilityStatus.untested);
    });

    test('a_failed_self_test_is_raised_again_after_a_restart', () {
      File('${tmp.path}${Platform.pathSeparator}versions.json').writeAsStringSync(jsonEncode({
        'selfTests': {
          '2.1.340': {'passed': false, 'reason': 'The plan was not approved.', 'atMs': 5}
        }
      }));
      final t = CompatibilityTracker(store: VersionStore.load(tmp.path))..setVersion('2.1.340');
      expect(t.current.status, CompatibilityStatus.drifted);
      expect(t.current.reason, contains('The plan was not approved.'));
    });

    test('a_drift_stored_by_an_older_build_without_details_shows_with_a_reason', () {
      File('${tmp.path}${Platform.pathSeparator}versions.json').writeAsStringSync(jsonEncode({
        'drifted': ['2.1.340']
      }));
      final t = CompatibilityTracker(store: VersionStore.load(tmp.path))..setVersion('2.1.340');
      expect(t.current.status, CompatibilityStatus.drifted);
      expect(t.current.reason, contains('self-test'));
    });

    test('keys_this_build_does_not_know_are_kept_when_it_saves', () {
      // A newer build wrote them; after a downgrade and an upgrade again they must still be
      // there (before: an older build's save dropped them, and the drift was lost).
      final f = File('${tmp.path}${Platform.pathSeparator}versions.json');
      f.writeAsStringSync(jsonEncode({
        'verified': ['2.1.338'],
        'futureThing': {'2.1.340': 'kept'},
        'anotherList': [1, 2],
      }));
      final t = CompatibilityTracker(store: VersionStore.load(tmp.path))..setVersion('2.1.340');
      t.recordWorking(WorkingKinds.question);
      final j = jsonDecode(f.readAsStringSync()) as Map;
      expect(j['futureThing'], {'2.1.340': 'kept'});
      expect(j['anotherList'], [1, 2]);
      expect(j['seenWorking'], {
        '2.1.340': ['question']
      });
    });

    test('a_passing_self_test_clears_a_drift_for_good', () {
      final t = CompatibilityTracker(store: VersionStore.load(tmp.path))..setVersion('2.1.340');
      t.drift(reason: 'r', session: 's', expected: 'e');
      expect(t.current.status, CompatibilityStatus.drifted);
      t.selfTestStarted();
      t.selfTestFinished(version: '2.1.340', passed: true);
      expect(t.current.status, CompatibilityStatus.ok);
      final again = CompatibilityTracker(store: VersionStore.load(tmp.path))..setVersion('2.1.340');
      expect(again.current.status, CompatibilityStatus.ok);
      expect(again.store.drifted, isEmpty);
      expect(again.store.driftDetails, isEmpty);
    });
  });

  group('learning from real use', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('perch_learn_'));
    tearDown(() {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    });

    test('each_kind_that_works_is_recorded_and_all_three_make_the_version_checked', () async {
      final store = VersionStore.load(tmp.path);
      final t = CompatibilityTracker(store: store)..setVersion('2.1.340');
      final changes = <Compatibility>[];
      final sub = t.changes.listen(changes.add);
      expect(t.current.status, CompatibilityStatus.untested);
      t.recordWorking(WorkingKinds.question);
      t.recordWorking(WorkingKinds.question); // again: nothing new
      t.recordWorking(WorkingKinds.transcript);
      t.recordWorking(WorkingKinds.permission);
      await Future<void>.delayed(Duration.zero);
      expect(t.current.status, CompatibilityStatus.untested);
      expect(t.current.seenWorking, unorderedEquals(['question', 'transcript', 'permission']));
      expect(seenWorkingLine(t.current), 'Seen working on 2.1.340: questions ✓, permissions ✓, plans —');
      expect(changes, hasLength(3));
      t.recordWorking(WorkingKinds.plan);
      await Future<void>.delayed(Duration.zero);
      expect(t.current.status, CompatibilityStatus.ok);
      expect(changes.last.status, CompatibilityStatus.ok);
      expect(store.verified, contains('2.1.340'));
      // Persisted: a restarted host knows.
      final again = CompatibilityTracker(store: VersionStore.load(tmp.path))..setVersion('2.1.340');
      expect(again.current.status, CompatibilityStatus.ok);
      // A newer version is unchecked again; the notes are read from after the verified one.
      again.setVersion('2.1.341');
      expect(again.current.status, CompatibilityStatus.untested);
      expect(again.newestChecked, '2.1.340');
      await sub.cancel();
    });

    test('progress_survives_a_restart', () {
      CompatibilityTracker(store: VersionStore.load(tmp.path))
        ..setVersion('2.1.340')
        ..recordWorking(WorkingKinds.plan);
      final t = CompatibilityTracker(store: VersionStore.load(tmp.path))..setVersion('2.1.340');
      expect(t.current.seenWorking, ['plan']);
      expect(seenWorkingLine(t.current), 'Seen working on 2.1.340: questions —, permissions —, plans ✓');
    });

    test('nothing_is_recorded_for_a_checked_version', () {
      final store = VersionStore.load(tmp.path);
      final t = CompatibilityTracker(store: store)..setVersion('2.1.323');
      t.recordWorking(WorkingKinds.question);
      expect(store.working('2.1.323'), isEmpty);
      expect(t.current.seenWorking, isEmpty);
    });

    test('a_drift_on_the_version_stops_it_from_being_promoted_even_after_a_restart', () {
      final store = VersionStore.load(tmp.path);
      final t = CompatibilityTracker(store: store)..setVersion('2.1.340');
      t.recordWorking(WorkingKinds.question);
      t.drift(reason: 'r', session: 's', expected: 'e');
      t.recordWorking(WorkingKinds.permission);
      expect(t.current.status, CompatibilityStatus.drifted);
      final again = CompatibilityTracker(store: VersionStore.load(tmp.path))..setVersion('2.1.340');
      expect(again.current.status, CompatibilityStatus.drifted); // the red banner comes back on restart
      again
        ..recordWorking(WorkingKinds.question)
        ..recordWorking(WorkingKinds.permission)
        ..recordWorking(WorkingKinds.plan);
      expect(again.current.status, CompatibilityStatus.drifted);
      expect(again.store.verified, isEmpty);
    });

    test('release_notes_are_read_for_an_unchecked_version_and_shown', () async {
      var fetches = 0;
      final store = VersionStore.load(tmp.path);
      final t = CompatibilityTracker(
          store: store,
          releaseNotes: ReleaseNotesScanner(
              store: store,
              fetch: (_) async {
                fetches++;
                return '# Changelog\n\n## 2.1.344\n\n- Fixed permission prompts wrapping\n\n## 2.1.343\n\n- Faster MCP\n';
              }));
      t.setVersion('2.1.323');
      await t.releaseNotesDone;
      expect(fetches, 0); // a checked version needs no notes
      t.setVersion('2.1.344');
      expect(t.current.releaseNotes, isNull); // still reading
      await t.releaseNotesDone;
      final f = t.current.releaseNotes!;
      expect(f.checked, isTrue);
      expect(f.versions, ['2.1.343', '2.1.344']);
      expect(f.relevantLines, ['Fixed permission prompts wrapping']);
    });

    test('notes_are_read_again_when_a_newer_version_is_verified_meanwhile', () async {
      final store = VersionStore.load(tmp.path);
      final afters = <String>[];
      final t = CompatibilityTracker(
          store: store,
          releaseNotes: ReleaseNotesScanner(
              store: store,
              fetch: (_) async => '# Changelog\n\n## 2.1.345\n\n- Faster\n\n## 2.1.344\n\n- Fixed permission prompts wrapping\n'));
      final sub = t.changes.listen((c) {
        if (c.releaseNotes != null) afters.add(c.releaseNotes!.versions.join(','));
      });
      t.setVersion('2.1.345');
      await t.releaseNotesDone;
      expect(t.current.releaseNotes!.versions, ['2.1.344', '2.1.345']);
      // Old sessions on 2.1.344 proved it works: the notes for 2.1.345 start after it.
      for (final k in WorkingKinds.required) {
        t.recordWorking(k, version: '2.1.344');
      }
      await Future<void>.delayed(Duration.zero);
      await t.releaseNotesDone;
      expect(t.newestChecked, '2.1.344');
      expect(t.current.releaseNotes!.versions, ['2.1.345']);
      await sub.cancel();
    });

    test('self_test_results_and_the_setting_show_in_the_status', () async {
      final store = VersionStore.load(tmp.path);
      final t = CompatibilityTracker(store: store, clock: () => DateTime.fromMillisecondsSinceEpoch(1000))
        ..setVersion('2.1.340');
      expect(t.current.selfTest!.enabled, isFalse);
      expect(t.current.selfTest!.state, SelfTestState.idle);
      t.setSelfTestEnabled(true);
      expect(VersionStore.load(tmp.path).selfTestNewVersions, isTrue);
      t.selfTestStarted();
      expect(t.current.selfTest!.state, SelfTestState.running);
      t.selfTestFinished(version: '2.1.340', passed: false, reason: 'The plan was not approved.', evidence: 'Step: plan');
      expect(t.current.status, CompatibilityStatus.drifted);
      expect(t.current.reason, contains('self-test'));
      expect(t.current.evidence, contains('Step: plan'));
      expect(t.current.selfTest!.state, SelfTestState.failed);
      expect(t.current.selfTest!.reason, 'The plan was not approved.');
      expect(VersionStore.load(tmp.path).selfTests['2.1.340']!.passed, isFalse);

      final u = CompatibilityTracker(store: VersionStore.load(tmp.path))..setVersion('2.1.343');
      u.selfTestStarted();
      u.selfTestFinished(version: '2.1.343', passed: true);
      expect(u.current.status, CompatibilityStatus.ok);
      expect(u.current.selfTest!.state, SelfTestState.passed);
      expect(VersionStore.load(tmp.path).verified, contains('2.1.343'));
    });
  });
}
