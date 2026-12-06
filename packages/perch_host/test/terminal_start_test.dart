import 'dart:async';
import 'dart:io';

import 'package:perch_host/src/console_typer.dart';
import 'package:perch_host/src/external_sessions.dart';
import 'package:perch_host/src/session_manager.dart';
import 'package:perch_host/src/terminal_window.dart';
import 'package:perch_protocol/perch_protocol.dart';
import 'package:test/test.dart';

import 'helpers.dart';

final sep = Platform.pathSeparator;

String screen(String name) => File('test${sep}fixtures${sep}screens$sep$name').readAsStringSync();

void main() {
  late Directory tmp;
  late Directory work;
  late FakeExternalSessions external;
  late FakeConsoleTyper console;
  late List<TerminalLaunch> launches;
  late SessionManager manager;

  /// What the fake window does when opened: adds a new terminal entry (or nothing).
  late void Function(TerminalLaunch) onLaunch;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('perch_ts_');
    work = Directory('${tmp.path}${sep}work')..createSync();
    external = FakeExternalSessions();
    console = FakeConsoleTyper(currentScreen: screen('idle_after_deny.txt'));
    launches = [];
    onLaunch = (l) => external.entries.add(external.entry(
        pid: 7777, sessionId: 'aaaaaaaa-0000-4000-8000-000000000001', cwd: work.path, name: l.args.contains('-n') ? l.args[l.args.indexOf('-n') + 1] : 'work-1a'));
    manager = SessionManager(
      launcher: fakeLauncher(),
      external: external,
      typer: console,
      claudeConfigDir: '${tmp.path}${sep}config',
      openWindow: (l) async {
        launches.add(l);
        onLaunch(l);
      },
      terminalStartTimeout: const Duration(milliseconds: 600),
      terminalPoll: const Duration(milliseconds: 20),
    );
  });

  tearDown(() async {
    await manager.dispose();
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('start_opens_terminal_then_types_first_instruction', () async {
    // A terminal already open in the same folder is not the new one.
    external.entries = [external.entry(pid: 1111, sessionId: 'bbbbbbbb-0000-4000-8000-000000000002', cwd: work.path)];
    final s = await manager.start(cwd: work.path, prompt: 'Say hi', name: 'Greeting', model: 'haiku');
    expect(launches, hasLength(1));
    final l = launches.single;
    expect(l.cwd, work.path);
    expect(l.args.skip(l.args.length - 4), ['-n', 'Greeting', '--model', 'haiku']);
    expect(l.environment.keys, isNot(contains('CLAUDECODE')));
    expect(console.calls.single, (pid: 7777, text: 'Say hi'));
    expect(s.id, 'aaaaaaaa-0000-4000-8000-000000000001');
    expect(s.origin, SessionOrigin.external);
    expect(s.name, 'Greeting');
    final listed = await manager.list();
    expect(listed.where((x) => x.id == s.id), hasLength(1));
    expect(listed.where((x) => x.origin == SessionOrigin.perch), isEmpty);
  });

  test('a_folder_spelled_with_other_capitals_finds_the_new_session', () async {
    // APFS (macOS) and NTFS ignore case: the phone may send ~/Desktop/Work/x while Claude
    // Code reports ~/Desktop/work/x for the same folder.
    if (!Platform.isMacOS && !Platform.isWindows) return markTestSkipped('case-insensitive disks only');
    final asked = '${tmp.path}${sep}WORK';
    expect(Directory(asked).existsSync(), isTrue, reason: 'the disk ignores case');
    final s = await manager.start(cwd: asked, prompt: 'Say hi', name: 'Greeting');
    expect(s.state, isNot(SessionState.blocked), reason: s.reason);
    expect(s.id, 'aaaaaaaa-0000-4000-8000-000000000001');
    expect(s.origin, SessionOrigin.external);
    expect(console.calls.single, (pid: 7777, text: 'Say hi'));
  });

  test('a_start_still_opening_its_terminal_holds_back_a_release_switch', () async {
    // The terminal opens, Claude Code appears and shows its box only later: until the
    // start has typed (or left pending) its first instruction, a switch would end the host
    // under it (the phone got no answer and the instruction was lost; Windows round).
    final appeared = Completer<void>();
    onLaunch = (l) => Future<void>.delayed(const Duration(milliseconds: 200), () {
          external.entries.add(external.entry(pid: 7777, sessionId: 'aaaaaaaa-0000-4000-8000-000000000001', cwd: work.path));
          appeared.complete();
        });
    expect(manager.quiet, isTrue);
    final started = manager.start(cwd: work.path, prompt: 'Say hi');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(manager.quiet, isFalse, reason: 'the terminal is still opening');
    await appeared.future;
    expect(manager.quiet, isFalse, reason: 'the first instruction is not typed yet');
    await started;
    expect(console.calls.single.text, 'Say hi');
    expect(manager.quiet, isTrue);
  });

  test('a_failed_start_leaves_the_host_quiet', () async {
    onLaunch = (_) {};
    final s = await manager.start(cwd: work.path, prompt: 'Say hi');
    expect(s.state, SessionState.blocked);
    expect(manager.quiet, isTrue);
  });

  test('a_first_instruction_waits_until_the_input_box_shows', () async {
    // An unknown start-up question: the instruction's Enter would answer it.
    console.currentScreen = screen('auto_mode_setup_2_1_332.txt');
    final s = await manager.start(cwd: work.path, prompt: 'Say hi');
    expect(console.calls, isEmpty, reason: 'nothing typed after the timeout');
    expect(s.state, isNot(SessionState.blocked), reason: 'not a failed start (no spawnFailed, no push)');
    expect(s.reason, pendingBoxReason);
    expect(manager.quiet, isFalse);

    // Still no box after a while: the phone is told once.
    manager.pendingNotice = Duration.zero;
    await manager.list();
    await manager.list();
    // The look after a listing runs on its own: wait for it.
    await waitUntil(() => manager.history(s.id).events.whereType<Notice>().any((n) => n.text.contains('still waiting')));
    final notes = manager.history(s.id).events.whereType<Notice>().where((n) => n.text.contains('still waiting'));
    expect(notes, hasLength(1));
    expect(console.calls, isEmpty);

    // The box shows: the next look types it.
    console.currentScreen = screen('idle_after_deny.txt');
    await manager.list();
    await waitUntil(() => console.calls.isNotEmpty);
    expect(console.calls.single, (pid: 7777, text: 'Say hi'));
    expect((await manager.list()).singleWhere((x) => x.id == s.id).reason, isNot(pendingBoxReason));
  });

  test('a_pending_instruction_that_could_not_be_typed_stays_pending', () async {
    console.currentScreen = screen('auto_mode_setup_2_1_332.txt');
    final s = await manager.start(cwd: work.path, prompt: 'Say hi');
    console
      ..currentScreen = screen('idle_after_deny.txt')
      ..result = false;
    await manager.list();
    await waitUntil(() => console.calls.isNotEmpty);
    expect((await manager.list()).singleWhere((x) => x.id == s.id).reason, pendingBoxReason, reason: 'kept for the next look');
    console.result = true;
    await waitUntil(() async => (await manager.list()).singleWhere((x) => x.id == s.id).reason != pendingBoxReason);
    final typed = console.calls.length;
    await manager.list();
    await manager.list();
    expect(console.calls.length, typed, reason: 'typed once it worked, then never again');
    expect(console.calls.map((c) => c.text).toSet(), {'Say hi'});
  });

  test('start_reports_trust_dialog_as_blocked', () async {
    console.currentScreen = screen('trust.txt');
    final s = await manager.start(cwd: work.path, prompt: 'Say hi');
    expect(s.state, SessionState.blocked);
    expect(s.reason, 'Trust this folder on the machine to continue');
    expect(s.origin, SessionOrigin.external);
    expect(console.calls, isEmpty);
    expect(launches.single.args, isNot(contains('-n')));
  });

  test('a_session_claude_code_lists_only_after_trust_keeps_its_first_id', () async {
    // Claude Code 2.1.325 lists a session in an untrusted folder only once it is trusted;
    // until then the host lists the process itself, as pid:<pid>.
    onLaunch = (_) => external.entries.add(ExternalSessions.unlistedEntry(7777, work.path, name: 'work'));
    console.currentScreen = screen('trust.txt');
    final s = await manager.start(cwd: work.path, prompt: 'Say hi');
    expect(s.id, 'pid:7777');
    expect(s.state, SessionState.blocked);
    expect(s.reason, 'Trust this folder on the machine to continue');

    // Trusted: Claude Code now lists it under its real id; it stays one session, pid:7777.
    external.entries = [external.entry(pid: 7777, sessionId: 'aaaaaaaa-0000-4000-8000-000000000001', cwd: work.path)];
    console.currentScreen = screen('idle_after_deny.txt');
    final listed = await manager.list();
    expect(listed.map((x) => x.id), ['pid:7777']);
    expect(listed.single.origin, SessionOrigin.external);
  });

  test('a_pid_session_that_starts_a_new_conversation_follows_its_new_id', () async {
    // /clear or /resume in the terminal: the same process, a new Claude Code session id.
    const first = 'aaaaaaaa-0000-4000-8000-000000000001';
    const second = 'aaaaaaaa-0000-4000-8000-000000000002';
    final project = Directory('${tmp.path}${sep}config${sep}projects${sep}x')..createSync(recursive: true);
    String user(String text) => '{"type":"user","message":{"role":"user","content":"$text"}}\n';
    File('${project.path}$sep$first.jsonl').writeAsStringSync(user('First conversation'));
    onLaunch = (_) => external.entries.add(ExternalSessions.unlistedEntry(7777, work.path, name: 'work'));
    console.currentScreen = screen('trust.txt');
    final s = await manager.start(cwd: work.path, prompt: 'Say hi');
    external.entries = [external.entry(pid: 7777, sessionId: first, cwd: work.path)];
    console.currentScreen = screen('idle_after_deny.txt');
    await manager.list();
    expect(manager.claudeSessionIdOf(s.id), first);

    // The old conversation ends (its SessionEnd hook), the new one is listed under the pid.
    await manager.handleHook({'session_id': first, 'hook_event_name': 'SessionEnd', 'cwd': work.path});
    File('${project.path}$sep$second.jsonl').writeAsStringSync(user('Second conversation'));
    external.entries = [external.entry(pid: 7777, sessionId: second, cwd: work.path)];
    final listed = (await manager.list()).single;
    expect(listed.id, 'pid:7777');
    expect(listed.live, isTrue, reason: 'the old id ended, the session did not');
    expect(manager.claudeSessionIdOf(s.id), second);
    await waitUntil(() => manager
        .history(s.id)
        .events
        .whereType<UserMessage>()
        .any((e) => e.text == 'Second conversation'));
    // Hooks of the new conversation reach the session.
    await manager.handleHook({'session_id': second, 'hook_event_name': 'UserPromptSubmit', 'cwd': work.path, 'prompt': 'go'});
    expect(manager.summaryOf(s.id)!.state, SessionState.working);
  });

  test('interrupting_a_terminal_session_presses_esc_in_its_terminal', () async {
    external.entries = [external.entry(pid: 4242, sessionId: 'cccccccc-0000-4000-8000-000000000003', cwd: work.path, status: 'busy')];
    final id = (await manager.list()).single.id;
    await manager.interrupt(id);
    expect(console.actions, contains('keys:${ConsoleKeys.escape}'));
    console.supported = false;
    await expectLater(manager.interrupt(id), throwsA(isA<CannotType>()));
  });

  test('unlisted_claude_processes_from_ps', () {
    const ps = '''
  7777 ttys004  claude --model haiku -n Perch self-test
  7778 ttys005  /Users/me/.local/bin/claude
  7779 ttys006  claude agents --json
  7780 ttys007  claude -p hello
  7781 ??       claude --model haiku
  7782 ttys008  claudette
  7783 ttys009  claude
''';
    expect(ExternalSessions.unlistedClaudes(ps, {7783}), [(pid: 7777, name: 'Perch'), (pid: 7778, name: null)]);
    final e = ExternalSessions.unlistedEntry(7778, '/w/proj');
    expect(e.summary.id, 'pid:7778');
    expect(e.summary.name, 'proj');
    expect(e.interactive, isTrue);
    expect(e.claudeSessionId, isNull);
    expect(e.summary.state, SessionState.waitingQuestion);
  });

  test('windows_command_lines_split_like_the_c_runtime', () {
    expect(ExternalSessions.windowsCommandLineArgs(r'"C:\Users\me\.local\bin\claude.exe" --model haiku -n "Perch self-test"'),
        [r'C:\Users\me\.local\bin\claude.exe', '--model', 'haiku', '-n', 'Perch self-test']);
    expect(ExternalSessions.windowsCommandLineArgs(r'claude.exe  -n say\"hi\" "a""b"'), ['claude.exe', '-n', 'say"hi"', 'a"b']);
    expect(ExternalSessions.windowsCommandLineArgs(r'claude "C:\dir\\"'), ['claude', r'C:\dir\']);
    expect(ExternalSessions.windowsCommandLineArgs(''), isEmpty);
  });

  test('claude_pids_from_tasklist', () {
    const csv = '"claude.exe","61500","Console","1","412,332 K"\r\n'
        '"claude.exe","700","Console","1","12 K"\r\n'
        'INFO: No tasks are running which match the specified criteria.\r\n';
    expect(ExternalSessions.pidsFromTasklist(csv), {61500, 700});
    expect(ExternalSessions.pidsFromTasklist('INFO: No tasks are running which match the specified criteria.'), isEmpty);
  });

  test('unlisted_claude_processes_on_windows', () {
    // What the Windows process helper prints: each claude.exe with its command line,
    // whether it has a console, and its working folder (with Windows' trailing backslash).
    const json = r'''[
 {"pid":7777,"console":true,"cwd":"D:\\work\\new\\","cmd":"\"C:\\Users\\me\\.local\\bin\\claude.exe\" --model haiku -n \"Perch self-test\""},
 {"pid":7778,"console":true,"cwd":"D:\\work\\other\\","cmd":"C:\\Users\\me\\.local\\bin\\CLAUDE.EXE"},
 {"pid":7779,"console":true,"cwd":"D:\\work\\","cmd":"claude.exe agents --json"},
 {"pid":7780,"console":true,"cwd":"D:\\work\\","cmd":"claude.exe -p hello"},
 {"pid":7781,"console":false,"cwd":"D:\\work\\","cmd":"claude.exe --model haiku"},
 {"pid":7782,"console":true,"cwd":null,"cmd":"claude.exe"},
 {"pid":7783,"console":true,"cwd":"D:\\","cmd":"claude.exe"},
 {"pid":7784,"console":true,"cwd":"C:\\Users\\me\\","cmd":"\"C:\\Users\\me\\AppData\\Local\\AnthropicClaude\\app-1.0\\claude.exe\" --type=renderer"}
]''';
    final out = ExternalSessions.parseWindowsProcesses(json);
    expect(out.unlisted, [
      (pid: 7777, name: 'Perch self-test', cwd: r'D:\work\new'),
      (pid: 7778, name: null, cwd: r'D:\work\other'),
      (pid: 7783, name: null, cwd: r'D:\'),
    ]);
    // Looked at and not sessions, or their folder cannot be read (7782, e.g. another
    // user's process): not asked about again while they run.
    expect(out.rejected, {7779, 7780, 7781, 7782, 7784});
    expect(ExternalSessions.parseWindowsProcesses('not json').unlisted, isEmpty);
    expect(windowsProcessScript.codeUnits.every((c) => c < 128), isTrue, reason: 'PowerShell 5.1 reads it as ANSI');
  });

  test('a_listing_already_running_does_not_forget_a_session_started_meanwhile', () async {
    // The 5-second listing asked Claude Code before the new terminal existed and answers
    // only after the session was watched: it must not forget it (the trust card and the
    // first instruction would be lost).
    final release = Completer<void>();
    external.onList = (call) async {
      if (call == 1) await release.future;
    };
    final slow = manager.list();
    await waitUntil(() => external.listCalls >= 1);
    console.currentScreen = screen('trust.txt');
    final s = await manager.start(cwd: work.path, prompt: 'Say hi');
    expect(s.reason, trustReason);
    release.complete();
    await slow;
    final again = (await manager.list()).where((x) => x.id == s.id).single;
    expect(again.state, SessionState.blocked);
    expect(again.reason, trustReason, reason: 'still waiting for the folder to be trusted');
    expect(manager.quiet, isFalse, reason: 'the first instruction is still pending');
  });

  test('the_first_instruction_waits_for_a_slow_input_box_after_trust_from_the_phone', () async {
    final m = SessionManager(
      launcher: fakeLauncher(),
      external: external,
      typer: console,
      claudeConfigDir: '${tmp.path}${sep}config',
      openWindow: (l) async => onLaunch(l),
      terminalStartTimeout: const Duration(milliseconds: 600),
      terminalPoll: const Duration(milliseconds: 20),
      answerPoll: const Duration(milliseconds: 10),
      answerTimeout: const Duration(milliseconds: 300),
    );
    addTearDown(m.dispose);
    console.currentScreen = screen('trust.txt');
    final s = await m.start(cwd: work.path, prompt: 'Say hi');
    m.history(s.id);
    await waitUntil(() => m.history(s.id).openPrompts.isNotEmpty);
    final card = m.history(s.id).openPrompts.single;
    // Trusted: Claude Code takes longer than the answer's patience to show its input box.
    console.onAction = (a) {
      if (a.startsWith('keys:')) {
        console.currentScreen = screen('trust.txt')
            .replaceFirst('❯ No, exit', '  No, exit')
            .replaceFirst('  Yes, I trust this folder', '❯ Yes, I trust this folder');
      }
      if (a == 'enter') console.currentScreen = 'Starting…\n';
    };
    await m.answerPrompt(s.id, card.promptId, const PermissionAnswer(allow: true));
    expect(console.calls, isEmpty);
    expect(m.quiet, isFalse, reason: 'the first instruction still waits');
    console.currentScreen = screen('idle_after_deny.txt');
    await m.list();
    await waitUntil(() => console.calls.isNotEmpty);
    expect(console.calls.single.text, 'Say hi');
    await m.list();
    expect(console.calls, hasLength(1), reason: 'typed once');
  });

  Iterable<Notice> notices(SessionManager m, String id, String words) =>
      m.history(id).events.whereType<Notice>().where((n) => n.text.contains(words));

  test('a_first_instruction_typed_but_not_sent_by_a_listing_is_told_to_the_phone', () async {
    console.currentScreen = screen('auto_mode_setup_2_1_332.txt');
    final s = await manager.start(cwd: work.path, prompt: 'Say hi');
    console
      ..currentScreen = screen('idle_after_deny.txt')
      ..outcome = TypeOutcome.typedNotSent;
    // The listing goes on (it used to stop halfway with the error).
    final listed = await manager.list();
    expect(listed.singleWhere((x) => x.id == s.id).reason, isNot(pendingBoxReason));
    expect(console.calls, hasLength(1));
    expect(notices(manager, s.id, 'not sent'), hasLength(1), reason: 'the phone learns it waits in the input box');
    expect(notices(manager, s.id, 'The first instruction'), hasLength(1));
    await manager.list();
    expect(console.calls, hasLength(1), reason: 'never typed twice');
    expect(manager.quiet, isTrue);
  });

  test('a_first_instruction_typed_but_not_sent_on_opening_the_session_does_not_escape', () async {
    // history() looks at the screen without waiting for it: an error there had no one to
    // catch it (and could end the host).
    console.currentScreen = screen('auto_mode_setup_2_1_332.txt');
    final s = await manager.start(cwd: work.path, prompt: 'Say hi');
    console
      ..currentScreen = screen('idle_after_deny.txt')
      ..outcome = TypeOutcome.dialog;
    manager.history(s.id);
    await waitUntil(() => notices(manager, s.id, 'not sent').isNotEmpty);
    expect(console.calls, hasLength(1));
  });

  test('a_first_instruction_typed_but_not_sent_after_trust_from_the_phone_is_a_notice', () async {
    final m = SessionManager(
      launcher: fakeLauncher(),
      external: external,
      typer: console,
      claudeConfigDir: '${tmp.path}${sep}config',
      openWindow: (l) async => onLaunch(l),
      terminalStartTimeout: const Duration(milliseconds: 600),
      terminalPoll: const Duration(milliseconds: 20),
      answerPoll: const Duration(milliseconds: 10),
      answerTimeout: const Duration(milliseconds: 300),
    );
    addTearDown(m.dispose);
    console.currentScreen = screen('trust.txt');
    final s = await m.start(cwd: work.path, prompt: 'Say hi');
    m.history(s.id);
    await waitUntil(() => m.history(s.id).openPrompts.isNotEmpty);
    final card = m.history(s.id).openPrompts.single;
    console.onAction = (a) {
      if (a.startsWith('keys:')) {
        console.currentScreen = screen('trust.txt')
            .replaceFirst('❯ No, exit', '  No, exit')
            .replaceFirst('  Yes, I trust this folder', '❯ Yes, I trust this folder');
      }
      if (a == 'enter') console.currentScreen = screen('idle_after_deny.txt');
    };
    console.outcome = TypeOutcome.partial;
    // The trust answer itself worked: no error for it.
    await m.answerPrompt(s.id, card.promptId, const PermissionAnswer(allow: true));
    expect(console.calls.single.text, 'Say hi');
    expect(notices(m, s.id, 'partly typed'), hasLength(1));
  });

  test('a_first_instruction_that_cannot_be_typed_is_tried_a_few_times_then_given_up', () async {
    console.currentScreen = screen('auto_mode_setup_2_1_332.txt');
    final s = await manager.start(cwd: work.path, prompt: 'Say hi');
    console
      ..currentScreen = screen('idle_after_deny.txt')
      ..result = false;
    for (var i = 0; i < 12; i++) {
      await manager.list();
    }
    expect(console.calls.length, manager.maxPendingTries, reason: 'not on every listing for ever');
    final gaveUp = notices(manager, s.id, 'gave up');
    expect(gaveUp, hasLength(1));
    expect(gaveUp.single.text, contains('Say hi'), reason: 'the owner can still copy it');
    expect((await manager.list()).singleWhere((x) => x.id == s.id).reason, isNot(pendingBoxReason));
    expect(manager.quiet, isTrue, reason: 'a release update can switch now');
  });

  test('an_unlisted_session_stuck_on_a_start_up_question_is_given_up_too', () async {
    // Claude Code lists a session only after its start-up questions: Perch finds it as an
    // unlisted `pid:` process, which counts as waiting. The waiting branch came first, so
    // neither the notice nor the give-up ever ran, and a release switch waited for ever
    // (live on Windows: Claude Code's first-run theme question).
    onLaunch = (l) => external.entries.add(ExternalSessions.unlistedEntry(7777, work.path));
    console.currentScreen = screen('auto_mode_setup_2_1_332.txt');
    final s = await manager.start(cwd: work.path, prompt: 'Say hi');
    expect(s.id, 'pid:7777');
    expect(manager.quiet, isFalse);
    manager.pendingNotice = Duration.zero;
    await manager.list();
    await manager.list();
    await waitUntil(() => notices(manager, s.id, 'still waiting').isNotEmpty);
    expect(notices(manager, s.id, 'still waiting'), hasLength(1));
    manager.pendingGiveUp = Duration.zero;
    await manager.list();
    await waitUntil(() => notices(manager, s.id, 'gave up').isNotEmpty);
    expect(notices(manager, s.id, 'gave up'), hasLength(1));
    expect(manager.quiet, isTrue, reason: 'a release update no longer waits for it');
    expect(console.calls, isEmpty);
  });

  test('an_unlisted_session_whose_input_box_shows_late_gets_its_first_instruction', () async {
    onLaunch = (l) => external.entries.add(ExternalSessions.unlistedEntry(7777, work.path));
    console.currentScreen = screen('auto_mode_setup_2_1_332.txt');
    final s = await manager.start(cwd: work.path, prompt: 'Say hi');
    expect(console.calls, isEmpty);
    console.currentScreen = screen('idle_after_deny.txt');
    await manager.list();
    await waitUntil(() => console.calls.isNotEmpty);
    expect(console.calls.single, (pid: 7777, text: 'Say hi'));
    expect(manager.quiet, isTrue);
    expect(notices(manager, s.id, 'gave up'), isEmpty);
  });

  test('a_first_instruction_whose_input_box_never_shows_is_given_up_after_a_while', () async {
    console.currentScreen = screen('auto_mode_setup_2_1_332.txt');
    final s = await manager.start(cwd: work.path, prompt: 'Say hi');
    expect(manager.quiet, isFalse);
    manager.pendingGiveUp = Duration.zero;
    await manager.list();
    expect(notices(manager, s.id, 'gave up'), hasLength(1));
    expect(manager.quiet, isTrue, reason: 'a release update no longer waits for it');
    console.currentScreen = screen('idle_after_deny.txt');
    await manager.list();
    await manager.list();
    expect(console.calls, isEmpty, reason: 'given up: never typed later out of the blue');
  });

  test('a_first_instruction_looks_at_the_screen_again_once_it_holds_the_typing_lock', () async {
    console.currentScreen = screen('auto_mode_setup_2_1_332.txt');
    final s = await manager.start(cwd: work.path, prompt: 'Say hi');
    console.currentScreen = screen('idle_after_deny.txt');
    // Something else types into the session (a card answer): the listing waits for it.
    final busy = Completer<void>();
    final other = manager.withTyping(7777, () => busy.future);
    final listing = manager.list();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    // Meanwhile Claude Code shows a question in place of the input box.
    console.currentScreen = screen('auto_mode_setup_2_1_332.txt');
    busy.complete();
    await other;
    await listing;
    expect(console.calls, isEmpty, reason: 'its Enter would have answered the question');
    expect((await manager.list()).singleWhere((x) => x.id == s.id).reason, pendingBoxReason);
    console.currentScreen = screen('idle_after_deny.txt');
    await manager.list();
    expect(console.calls.single.text, 'Say hi');
  });

  test('a_new_session_listed_under_a_pid_makes_the_console_forget_its_old_process', () async {
    // Windows reuses pids fast: a new claude with an old session's pid must not be refused
    // for the host's whole life because the old one started at another time.
    const a = 'aaaaaaaa-0000-4000-8000-00000000000a';
    const b = 'aaaaaaaa-0000-4000-8000-00000000000b';
    external.entries = [external.entry(pid: 4242, sessionId: a, cwd: work.path)];
    await manager.list();
    expect(console.forgotten, [4242], reason: 'first listed: whatever was known before is not this session');
    console.forgotten.clear();
    await manager.list();
    expect(console.forgotten, isEmpty, reason: 'the same session: its process is still checked');
    external.entries = [external.entry(pid: 4242, sessionId: b, cwd: work.path)];
    await manager.list();
    expect(console.forgotten, [4242]);
    console.forgotten.clear();
    external.entries = [];
    await manager.list();
    expect(console.forgotten, [4242], reason: 'gone from the listing');
    console.forgotten.clear();
    // A listing that failed says nothing about the pids.
    external.entries = [external.entry(pid: 4242, sessionId: a, cwd: work.path)];
    external.failing = true;
    await manager.list();
    expect(console.forgotten, isEmpty);
  });

  test('a_session_started_from_the_phone_under_a_reused_pid_is_learnt_before_it_is_typed_into', () async {
    external.entries = [external.entry(pid: 7777, sessionId: 'bbbbbbbb-0000-4000-8000-00000000000b', cwd: tmp.path)];
    await manager.list();
    external.entries = [];
    console.forgotten.clear();
    // No listing in between: the new claude got the old one's pid.
    await manager.start(cwd: work.path, prompt: 'Say hi');
    expect(console.forgotten, [7777]);
    expect(console.calls.single.text, 'Say hi');
  });

  test('start_times_out_with_spawn_failed', () async {
    onLaunch = (_) {};
    final s = await manager.start(cwd: work.path, prompt: 'Say hi');
    expect(s.state, SessionState.blocked);
    expect(s.reason, contains('did not start'));
    expect(console.calls, isEmpty);
    expect(await manager.list(), isEmpty);
  });

  test('unsupported_platform_falls_back_to_hidden_session', () async {
    console.supported = false;
    final s = await manager.start(cwd: work.path, prompt: 'echo hello');
    expect(launches, isEmpty);
    expect(s.origin, SessionOrigin.perch);
    expect(console.calls, isEmpty);
  });

  test('command_line_quotes_and_strips_cmd_metacharacters', () {
    expect(terminalCommandLine('claude', ['-n', 'Fix the "login" 100% & more', '--model', 'haiku']),
        'claude -n "Fix the \'login\' 100 & more" --model haiku');
    expect(terminalCommandLine(r'C:\Program Files\claude.exe', []), r'"C:\Program Files\claude.exe"');
  });
}
