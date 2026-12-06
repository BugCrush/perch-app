// How the session manager keeps track of terminal sessions across listings: a failed
// `claude agents --json`, listings that overlap with a session being watched, ids that
// change under a running process.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:perch_host/src/session_manager.dart';
import 'package:perch_protocol/perch_protocol.dart';
import 'package:test/test.dart';

import 'helpers.dart';

const sid = '33333333-4444-4555-8666-777777777777';
final sep = Platform.pathSeparator;

const bash = {'command': 'touch tracking-test.txt', 'description': 'Create a file'};

/// A hook input like the ones Claude Code sends (synthetic values).
Map<String, dynamic> hook(String event, [Map<String, dynamic> extra = const {}, String session = sid]) => {
      'session_id': session,
      'transcript_path': '/Users/someone/.claude/projects/x/$session.jsonl',
      'cwd': '/Users/someone/project',
      'hook_event_name': event,
      'permission_mode': 'default',
      ...extra,
    };

String userLine(String text) => jsonEncode({
      'type': 'user',
      'message': {'role': 'user', 'content': text}
    });

void main() {
  late Directory tmp;
  late Directory project;
  late FakeExternalSessions external;
  late FakeConsoleTyper console;
  late SessionManager manager;
  late List<String> closed;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('perch_trk_');
    project = Directory('${tmp.path}${sep}config${sep}projects${sep}x')..createSync(recursive: true);
    File('${project.path}$sep$sid.jsonl').writeAsStringSync('${userLine('Do the thing.')}\n');
    external = FakeExternalSessions()
      ..entries = [
        FakeExternalSessions().entry(pid: 4242, sessionId: sid, cwd: '/Users/someone/project', status: 'busy')
      ];
    console = FakeConsoleTyper()..operable = false;
    manager = SessionManager(
      launcher: fakeLauncher(),
      external: external,
      typer: console,
      claudeConfigDir: '${tmp.path}${sep}config',
      answerPoll: const Duration(milliseconds: 5),
      answerTimeout: const Duration(milliseconds: 300),
      hookGrace: const Duration(seconds: 30),
    );
    closed = [];
    manager.promptsClosed.listen((p) => closed.add(p.promptId));
  });

  tearDown(() async {
    await manager.dispose();
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 30));

  /// A held PermissionRequest hook (the terminal is one Perch cannot type into).
  Future<Future<Map<String, dynamic>?>> hold() async {
    final f = manager.holdPermissionHook(hook('PermissionRequest', {'tool_name': 'Bash', 'tool_input': bash}));
    await waitUntil(() => manager.isHoldingHook(sid), timeout: const Duration(seconds: 5));
    return f;
  }

  void append(String line) => File('${project.path}$sep$sid.jsonl').writeAsStringSync('$line\n', mode: FileMode.append);

  String toolUse(String id, String name, Map<String, dynamic> input) => jsonEncode({
        'type': 'assistant',
        'message': {
          'role': 'assistant',
          'content': [
            {'type': 'tool_use', 'id': id, 'name': name, 'input': input}
          ]
        }
      });

  group('cards', () {
    test('a card answered while the screen was being read does not open again', () async {
      console.operable = true;
      external.entries = [
        external.entry(pid: 4242, sessionId: sid, cwd: '/Users/someone/project', status: 'waiting', waitingFor: 'permission prompt')
      ];
      append(toolUse('toolu_B', 'Bash', bash));
      await manager.list();
      // The first screen read (the card worked out from the transcript) is slow.
      final release = Completer<void>();
      console.onScreen = (n) async {
        if (n == 1) await release.future;
      };
      manager.history(sid); // watched: the card is worked out in the background
      await waitUntil(() => console.screenCalls >= 1);
      // Meanwhile the hooks open the card and close it: answered at the machine.
      await manager.handleHook(hook('PermissionRequest', {'tool_name': 'Bash', 'tool_input': bash}));
      expect(manager.history(sid).openPrompts.single.promptId, 'toolu_B');
      await manager.handleHook(
          hook('PostToolUse', {'tool_name': 'Bash', 'tool_input': bash, 'tool_use_id': 'toolu_B', 'tool_response': 'ok'}));
      expect(manager.history(sid).openPrompts, isEmpty);
      final reopened = <String>[];
      manager.promptsOpened.listen((p) => reopened.add(p.prompt.promptId));
      release.complete();
      await settle();
      await settle();
      expect(reopened, isEmpty, reason: 'answered: not opened again');
      expect(manager.history(sid).openPrompts, isEmpty, reason: 'the listing still says waiting, but it was answered');
    });

    test('the same request in a later turn opens a card again', () async {
      // No tool use in the transcript: the card is named after its content (hook:<hash>).
      console.operable = true;
      await manager.list();
      manager.history(sid);
      final request = hook('PermissionRequest', {'tool_name': 'Bash', 'tool_input': bash});
      await manager.handleHook(request);
      final first = manager.history(sid).openPrompts.single.promptId;
      expect(first, startsWith('hook:'));
      await manager.handleHook(hook('PostToolUse', {'tool_name': 'Bash', 'tool_input': bash, 'tool_response': 'ok'}));
      expect(manager.history(sid).openPrompts, isEmpty);
      // Within the turn the same request is the one answered.
      await manager.handleHook(request);
      expect(manager.history(sid).openPrompts, isEmpty);
      await manager.handleHook(hook('Stop'));
      // A later turn asks the very same thing: a new request.
      await manager.handleHook(hook('UserPromptSubmit', {'prompt': 'again'}));
      await manager.handleHook(request);
      expect(manager.history(sid).openPrompts.single.promptId, first);
    });
  });

  group('hooks', () {
    test('a second hook for a session not known yet waits for the listing already running', () async {
      final release = Completer<void>();
      external.onList = (n) async {
        if (n == 1) await release.future;
      };
      final first = manager.handleHook(hook('SessionStart', {'source': 'startup'}));
      await waitUntil(() => external.listCalls >= 1);
      final second = manager.handleHook(hook('UserPromptSubmit', {'prompt': 'go'}));
      await settle();
      release.complete();
      await Future.wait([first, second]).timeout(const Duration(seconds: 5));
      expect(manager.summaryOf(sid)!.state, SessionState.working, reason: 'the second hook was not dropped');
      expect(external.listCalls, 1, reason: 'one listing for both');
    });
  });

  group('a failed listing', () {
    test('keeps every watched session, its held hook and its usage-limit pause', () async {
      await manager.list();
      manager.history(sid); // watched
      final pending = await hold();
      manager.limits.hit(sid);
      expect(manager.limits.isPaused(sid), isTrue);

      external.failing = true;
      final listed = await manager.list();
      expect(listed.map((s) => s.id), contains(sid));
      expect(listed.firstWhere((s) => s.id == sid).live, isTrue);
      expect(manager.isHoldingHook(sid), isTrue, reason: 'the hook still waits for the phone');
      expect(manager.history(sid).openPrompts, hasLength(1));
      expect(manager.limits.isPaused(sid), isTrue, reason: 'not pruned on a failed listing');
      var done = false;
      unawaited(pending.then((_) => done = true));
      await settle();
      expect(done, isFalse);

      // The session really is gone: forgotten, its hook let go with no decision.
      external
        ..failing = false
        ..entries = [];
      await manager.list();
      expect(await pending.timeout(const Duration(seconds: 2)), isNull);
      expect(manager.isHoldingHook(sid), isFalse);
      await settle();
      expect(closed, hasLength(1), reason: 'its card closes on every device');
      expect(manager.limits.isPaused(sid), isFalse);
    });

    test('keeps a session only listed (not watched)', () async {
      await manager.list();
      external.failing = true;
      expect((await manager.list()).map((s) => s.id), [sid]);
      expect(manager.summaryOf(sid)?.live, isTrue);
    });
  });
}
