import 'dart:convert';
import 'dart:io';

import 'package:perch_host/src/console_typer.dart';
import 'package:perch_host/src/mac_console.dart';
import 'package:perch_host/src/mac_helper.dart';
import 'package:perch_host/src/terminal_window.dart';
import 'package:test/test.dart';

const terminalApp = '/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal';
const warpApp = '/Applications/Warp.app/Contents/MacOS/stable';

/// ps rows: Terminal (100) > login (110) > zsh (120) > claude (130) on ttys004;
/// Warp (200) > Warp helper (210) > zsh (220, 240) > claude (230 on ttys001, 250 on ttys002);
/// a claude (300) with no terminal.
const ps = '''
  100     1 ??       $terminalApp
  110   100 ttys004  login
  120   110 ttys004  -zsh
  130   120 ttys004  claude
  200     1 ??       $warpApp
  210   200 ??       $warpApp
  220   210 ttys001  -zsh
  230   220 ttys001  claude
  240   210 ttys002  -zsh
  250   240 ttys002  claude
  300     1 ??       claude
''';

/// A Warp with windows of tabs: titles per tab, the front tab per window, a session's
/// title change when its tty gets a marker, and Cmd-Shift-] / Cmd-n tab switching.
class FakeHelper extends MacHelper {
  FakeHelper() : super(binDir: '/nonexistent');

  /// Window → tabs (front window first); each tab: tty and title.
  final List<List<({String tty, String title})>> tabs = [];
  final List<int> front = [];

  /// Ttys whose title Warp shows as its own (waiting for an answer): markers do not show.
  final Set<String> overridden = {};
  final List<List<KeyStep>> posted = [];
  final Map<String, String> screens = {};

  void setTitle(String tty, String title) {
    if (overridden.contains(tty)) return;
    for (final w in tabs) {
      for (var i = 0; i < w.length; i++) {
        if (w[i].tty == tty) w[i] = (tty: tty, title: title);
      }
    }
  }

  ({String tty, String title}) frontTab(int w) => tabs[w][front[w]];

  @override
  Future<List<String>?> titles(int pid) async => [for (var w = 0; w < tabs.length; w++) frontTab(w).title];

  @override
  Future<List<AxWindow>?> windows(int pid) async =>
      [for (var w = 0; w < tabs.length; w++) AxWindow(frontTab(w).title, screens[frontTab(w).tty] ?? '')];

  bool isTrusted = true;

  @override
  Future<bool> trusted() async => isTrusted;

  @override
  Future<({int? index, List<String> before})?> mark(int pid, String tty, String marker) async {
    final before = (await titles(pid))!;
    setTitle(tty, marker);
    final i = (await titles(pid))!.indexOf(marker);
    return (index: i < 0 ? null : i, before: before);
  }

  @override
  Future<bool> raise(int pid, int index) async {
    tabs.insert(0, tabs.removeAt(index));
    front.insert(0, front.removeAt(index));
    return true;
  }

  /// The owner is using the machine: every `send` with a `since` is refused.
  bool ownerActive = false;
  final List<MacSend> sends = [];

  @override
  Future<MacSendResult> send(int pid, MacSend spec) async {
    sends.add(spec);
    if (ownerActive && spec.since != null) return (outcome: MacSendOutcome.ownerActive, posted: 0);
    var posted = 0;
    final tty = spec.tty, marker = spec.marker;
    String? restore;
    if (tty != null && marker != null) {
      final before = (await titles(pid))!;
      setTitle(tty, marker);
      final i = (await titles(pid))!.indexOf(marker);
      if (i < 0) return (outcome: MacSendOutcome.notFront, posted: 0);
      restore = before[i];
      if (i > 0) await raise(pid, i);
    }
    if (spec.switchKeys.isNotEmpty) {
      await postSteps(pid, spec.switchKeys);
      posted += spec.switchKeys.length;
    }
    if (spec.proof.isNotEmpty) {
      final text = proofText(screens[frontTab(0).tty] ?? '');
      if (!spec.proof.any(text.contains)) return (outcome: MacSendOutcome.noProof, posted: posted);
    }
    if (spec.steps.isNotEmpty) {
      await postSteps(pid, spec.steps);
      posted += spec.steps.length;
    }
    if (restore != null) setTitle(tty!, restore);
    return (outcome: MacSendOutcome.ok, posted: posted);
  }

  @override
  Future<PostResult> postSteps(int pid, List<KeyStep> steps) async {
    posted.add(steps);
    for (final s in steps) {
      if (s is KeyPress && s.flags == (MacKeys.command | MacKeys.shift)) {
        final d = s.code == MacKeys.rightBracket ? 1 : -1;
        front[0] = (front[0] + d) % tabs[0].length;
      } else if (s is KeyPress && s.flags == MacKeys.command) {
        front[0] = MacTerminalConsole.digitKeys.indexOf(s.code);
      }
    }
    return PostResult.ok;
  }
}

/// A helper whose posts take a moment (so concurrent operations could interleave) and that
/// reports each post to [onPost] as it lands.
class _SlowHelper extends FakeHelper {
  final void Function(List<KeyStep> steps) onPost;
  _SlowHelper(this.onPost);

  /// What `postSteps` answers (in turn; the last one repeats).
  List<PostResult> results = [PostResult.ok];
  var _calls = 0;

  @override
  Future<PostResult> postSteps(int pid, List<KeyStep> steps) async {
    await Future<void>.delayed(const Duration(milliseconds: 5));
    posted.add(steps);
    onPost(steps);
    final r = results[_calls < results.length ? _calls : results.length - 1];
    _calls++;
    return r;
  }
}

void main() {
  late FakeHelper helper;
  late List<List<String>> runs;
  late String terminalOut;
  late String warpDbOut;
  late Map<int, String> cwds;
  late MacTerminalConsole console;

  setUp(() {
    helper = FakeHelper();
    runs = [];
    terminalOut = 'ok\n';
    warpDbOut = '';
    cwds = {};
    console = MacTerminalConsole(
      helper: helper,
      available: true,
      settle: Duration.zero,
      beforeSubmit: Duration.zero,
      ownerWait: Duration.zero,
      warpDb: '/db',
      run: (exe, args) async {
        runs.add([exe, ...args]);
        if (exe == '/bin/ps') return (exitCode: 0, stdout: ps);
        if (exe == '/usr/bin/osascript') return (exitCode: 0, stdout: terminalOut);
        if (exe == '/usr/sbin/lsof') return (exitCode: 0, stdout: 'p1\nfcwd\nn${cwds[int.parse(args[2])] ?? '/x'}\n');
        if (exe == '/usr/bin/sqlite3') return (exitCode: 0, stdout: warpDbOut);
        return (exitCode: 1, stdout: '');
      },
      writeTty: (tty, data) async {
        final m = RegExp(r'^\x1b\]0;(.*)\x1b\\$').firstMatch(data);
        if (m != null) helper.setTitle(tty, m[1]!);
      },
    );
  });

  test('finds_the_terminal_app_from_the_claude_process', () {
    final rows = MacTerminalConsole.parsePs(ps);
    expect(MacTerminalConsole.targetFrom(rows, 130).toString(), 'MacTarget(MacTerminalApp.terminal, 100, /dev/ttys004)');
    // Warp: the topmost Warp process is the app.
    expect(MacTerminalConsole.targetFrom(rows, 250).toString(), 'MacTarget(MacTerminalApp.warp, 200, /dev/ttys002)');
    expect(MacTerminalConsole.targetFrom(rows, 300), isNull);
    expect(MacTerminalConsole.targetFrom(rows, 999), isNull);
  });

  test('keys_become_key_codes_and_text', () {
    final steps = MacTerminalConsole.stepsFor('2${ConsoleKeys.down}${ConsoleKeys.down}é ✓${ConsoleKeys.enter}');
    expect(steps.map((s) => s.arg).toList(), [
      TextStep('2').arg,
      'k:${MacKeys.down}',
      'k:${MacKeys.down}',
      't:${base64Encode(utf8.encode('é ✓'))}',
      'k:${MacKeys.enter}',
    ]);
    expect(MacTerminalConsole.pasteOf('a\r\nb'), '\x1b[200~a\nb\x1b[201~');
  });

  test('screen_text_keeps_the_last_rows', () {
    expect(MacTerminalConsole.screenText('a  \n\nb\nc\n\n\n', rows: 2), 'b\nc\n');
    expect(MacTerminalConsole.screenText('\n\n'), '');
  });

  group('terminal_app', () {
    test('screen_is_the_tabs_contents_found_by_tty', () async {
      terminalOut = 'ok\n❯ 1. Yes\n  2. No\n';
      expect(await console.screen(130), '❯ 1. Yes\n  2. No\n');
      final call = runs.lastWhere((r) => r.first == '/usr/bin/osascript');
      expect(call.sublist(call.length - 2), ['/dev/ttys004', 'screen']);
      expect(call[2], MacTerminalConsole.terminalScript);
    });

    test('keys_bring_the_tab_forward_then_post_to_terminal', () async {
      expect(await console.keys(130, '2'), isTrue);
      expect(runs.lastWhere((r) => r.first == '/usr/bin/osascript').last, 'front');
      expect(helper.posted.single.map((s) => s.arg), [TextStep('2').arg]);
    });

    test('a_tab_that_cannot_be_brought_forward_gets_nothing', () async {
      terminalOut = 'error not-front';
      expect(await console.keys(130, '2'), isFalse);
      expect(await console.type(130, 'hi'), isFalse);
      expect(helper.posted, isEmpty);
    });

    test('a_dialog_that_opened_after_the_paste_gets_no_enter', () async {
      var pasted = false;
      console = MacTerminalConsole(
          helper: helper,
          available: true,
          settle: Duration.zero,
          beforeSubmit: Duration.zero,
          run: (exe, args) async {
            if (exe == '/bin/ps') return (exitCode: 0, stdout: ps);
            if (args.last == 'screen') {
              pasted = helper.posted.isNotEmpty;
              return (exitCode: 0, stdout: 'ok\nDo you want to proceed?\n❯ 1. Yes\n  2. No\nEsc to cancel\n');
            }
            return (exitCode: 0, stdout: 'ok\n');
          });
      expect(await console.typeMessage(130, 'hello'), TypeOutcome.dialog);
      expect(pasted, isTrue, reason: 'the screen was read after the paste');
      expect(helper.posted.expand((p) => p).map((s) => s.arg), isNot(contains('k:${MacKeys.enter}')));
    });

    test('an_enter_that_fails_leaves_the_message_typed_not_sent', () async {
      var fronts = 0;
      console = MacTerminalConsole(
          helper: helper,
          available: true,
          settle: Duration.zero,
          beforeSubmit: Duration.zero,
          run: (exe, args) async {
            if (exe == '/bin/ps') return (exitCode: 0, stdout: ps);
            if (args.last == 'front' && ++fronts > 1) return (exitCode: 0, stdout: 'error not-front');
            return (exitCode: 0, stdout: 'ok\n');
          });
      expect(await console.typeMessage(130, 'hello'), TypeOutcome.typedNotSent);
    });

    test('an_enter_that_fails_once_is_tried_again_with_the_tab_found_again', () async {
      var fronts = 0;
      console = MacTerminalConsole(
          helper: helper,
          available: true,
          settle: Duration.zero,
          beforeSubmit: Duration.zero,
          run: (exe, args) async {
            if (exe == '/bin/ps') return (exitCode: 0, stdout: ps);
            if (args.last == 'front' && ++fronts == 2) return (exitCode: 0, stdout: 'error not-front');
            return (exitCode: 0, stdout: 'ok\n');
          });
      expect(await console.typeMessage(130, 'hello'), TypeOutcome.sent);
      expect(fronts, 3);
      expect(helper.posted.map((p) => p.single.arg), [TextStep(MacTerminalConsole.pasteOf('hello')).arg, 'k:${MacKeys.enter}']);
    });

    test('type_pastes_then_presses_enter_separately', () async {
      expect(await console.type(130, 'two\nlines'), isTrue);
      expect(helper.posted.map((p) => p.map((s) => s.arg).toList()), [
        [TextStep('\x1b[200~two\nlines\x1b[201~').arg],
        ['k:${MacKeys.enter}'],
      ]);
    });
  });

  test('without_the_accessibility_permission_nothing_is_typed', () async {
    final lines = <String>[];
    console = MacTerminalConsole(
        helper: helper..isTrusted = false,
        available: true,
        log: lines.add,
        run: (exe, args) async => exe == '/bin/ps' ? (exitCode: 0, stdout: ps) : (exitCode: 0, stdout: 'ok\n'));
    expect(await console.type(130, 'hi'), isFalse);
    expect(helper.posted, isEmpty);
    expect(lines.single, contains('Accessibility'));
  });

  test('no_terminal_means_no_typing', () async {
    expect(await console.type(300, 'hi'), isFalse);
    expect(await console.screen(300), isNull);
    expect(await console.bringForward(300), isFalse);
    expect(helper.posted, isEmpty);
  });

  group('warp', () {
    setUp(() {
      helper.tabs.add([(tty: '/dev/ttys001', title: 'One'), (tty: '/dev/ttys002', title: 'Two')]);
      helper.front.add(0);
      helper.screens['/dev/ttys001'] = 'screen one';
      helper.screens['/dev/ttys002'] = 'screen two';
    });

    test('front_tab_is_read_and_its_title_put_back', () async {
      expect(await console.screen(230), 'screen one\n');
      expect(helper.tabs[0][0].title, 'One');
      expect(helper.posted, isEmpty);
    });

    test('a_background_tab_is_never_switched_to_for_reading', () async {
      expect(await console.screen(250), isNull);
      expect(helper.front, [0]);
      expect(helper.posted, isEmpty);
    });

    test('typing_switches_to_the_sessions_tab_by_its_marker', () async {
      expect(await console.type(250, 'hello'), isTrue);
      expect(helper.front, [1]);
      final typed = helper.posted.where((p) => p.any((s) => s is TextStep || s.arg == 'k:${MacKeys.enter}')).toList();
      expect(typed.map((p) => p.single.arg), [TextStep(MacTerminalConsole.pasteOf('hello')).arg, 'k:${MacKeys.enter}']);
      expect(await console.screen(250), 'screen two\n');
    });

    test('a_session_in_no_tab_is_not_typed_into_and_tabs_are_put_back', () async {
      helper.tabs[0][1] = (tty: '/dev/ttys009', title: 'Other');
      expect(await console.type(250, 'hello'), isFalse);
      expect(helper.front, [0]);
      expect(helper.posted.expand((p) => p).whereType<TextStep>(), isEmpty);
    });

    test('a_tab_in_another_window_is_found_by_raising_it', () async {
      helper.tabs.insert(0, [(tty: '/dev/ttys007', title: 'Seven')]);
      helper.front.insert(0, 0);
      expect(await console.bringForward(250), isTrue);
      expect(helper.frontTab(0).tty, '/dev/ttys002');
    });

    test('while_warp_shows_its_own_title_answering_finds_the_tab_by_folder', () async {
      helper.overridden.add('/dev/ttys002');
      cwds[250] = '/work/b';
      warpDbOut = '1\t1\t/work/a\t0\n1\t2\t/work/b\t0\n';
      // What proves the tab is this session's: its own last words.
      console.recentText = (pid) => pid == 250 ? ['The build passed with no warnings.'] : const [];
      helper.screens['/dev/ttys002'] = '● The build passed with no\n  warnings.\n';
      // Answering: Cmd-2, then the screen can be read while Warp says it is in front.
      expect(await console.bringForward(250), isTrue);
      expect(helper.front, [1]);
      warpDbOut = '1\t1\t/work/a\t1\n1\t2\t/work/b\t1\n';
      expect(await console.screen(250), '● The build passed with no\n  warnings.\n');
      expect(await console.keys(250, '1'), isTrue);

      // A message by folder match needs Claude Code's input box on that tab.
      helper.posted.clear();
      expect(await console.type(250, 'hello'), isFalse);
      expect(helper.posted, isEmpty);
      final rule = '─' * 80;
      helper.screens['/dev/ttys002'] = '● The build passed with no\n  warnings.\n$rule\n❯ \n$rule\n';
      expect(await console.type(250, 'hello'), isTrue);
      expect(helper.posted.map((p) => p.single.arg), [TextStep(MacTerminalConsole.pasteOf('hello')).arg, 'k:${MacKeys.enter}']);
    });

    test('folder_match_needs_exactly_one_tab_in_one_window', () async {
      helper.overridden.add('/dev/ttys002');
      cwds[250] = '/work/a';
      warpDbOut = '1\t1\t/work/a\t0\n1\t2\t/work/a\t0\n';
      expect(await console.bringForward(250), isFalse);
      expect(helper.front, [0]);
    });
  });

  group('warp_checks_and_posts_in_one_helper_run', () {
    final rule = '─' * 80;
    setUp(() {
      helper.tabs.add([(tty: '/dev/ttys001', title: 'One'), (tty: '/dev/ttys002', title: 'Two')]);
      helper.front.add(0);
      helper.screens['/dev/ttys001'] = 'screen one';
      helper.screens['/dev/ttys002'] = 'screen two';
    });

    test('a_tab_found_by_its_marker_gets_its_keys_in_the_same_run_that_checks_the_marker', () async {
      expect(await console.typeMessage(230, 'hello'), TypeOutcome.sent);
      final withKeys = helper.sends.where((x) => x.steps.isNotEmpty).toList();
      expect(withKeys.map((x) => x.steps.single.arg),
          [TextStep(MacTerminalConsole.pasteOf('hello')).arg, 'k:${MacKeys.enter}']);
      for (final x in withKeys) {
        expect(x.tty, '/dev/ttys001');
        expect(x.marker, startsWith('Perch '));
        expect(x.since, isNotNull);
      }
      expect(helper.tabs[0][0].title, 'One', reason: 'the title is put back');
    });

    test('nothing_is_switched_or_typed_while_the_owner_is_using_the_mac', () async {
      helper.ownerActive = true;
      expect(await console.typeMessage(250, 'hello'), TypeOutcome.notTyped);
      expect(helper.front, [0], reason: 'no tab switched under the owner');
      expect(helper.posted, isEmpty);
      // The front tab too: its keys wait for the owner.
      expect(await console.typeMessage(230, 'hello'), TypeOutcome.notTyped);
      expect(helper.posted, isEmpty);
    });

    test('tabs_are_gone_through_at_most_once_per_operation', () async {
      helper.tabs[0][1] = (tty: '/dev/ttys009', title: 'Other');
      expect(await console.typeMessage(250, 'hello'), TypeOutcome.notTyped);
      final cycled = helper.posted.length;
      expect(cycled, greaterThan(0));
      expect(await console.typeMessage(250, 'hello'), TypeOutcome.notTyped);
      expect(helper.posted.length, cycled, reason: 'no second round of tab switches');
      expect(helper.front, [0], reason: 'gone round to the first tab: nothing to put back');
    });

    test('tabs_with_the_same_title_do_not_end_the_round_early', () async {
      // Three tabs all titled "zsh"; the session is the third.
      helper.tabs[0] = [(tty: '/dev/ttys001', title: 'zsh'), (tty: '/dev/ttys007', title: 'zsh'), (tty: '/dev/ttys002', title: 'zsh')];
      warpDbOut = '1\t1\t/a\t0\n1\t2\t/b\t0\n1\t3\t/c\t0\n';
      expect(await console.typeMessage(250, 'hello'), TypeOutcome.sent);
      expect(helper.frontTab(0).tty, '/dev/ttys002');
    });

    for (final db in ['1\t1\t/a\t1\n1\t2\t/b\t1\n1\t3\t/c\t1\n', '']) {
      test('the_owners_tab_is_put_back_when_the_session_is_in_no_tab${db.isEmpty ? '_tab_count_unknown' : ''}',
          () async {
        helper.tabs[0] = [(tty: '/dev/ttys001', title: 'zsh'), (tty: '/dev/ttys007', title: 'zsh'), (tty: '/dev/ttys008', title: 'Three')];
        helper.front[0] = 1;
        warpDbOut = db;
        expect(await console.typeMessage(250, 'hello'), TypeOutcome.notTyped);
        expect(helper.front, [1], reason: 'the owner is left on the tab they had in front');
      });
    }

    test('a_tab_found_by_folder_needs_the_sessions_own_words_on_screen', () async {
      helper.overridden.add('/dev/ttys002');
      cwds[250] = '/work/b';
      warpDbOut = '1\t1\t/work/a\t0\n1\t2\t/work/b\t0\n';
      // Nothing known of the session: no proof possible, no switch to a tab by folder.
      expect(await console.bringForward(250), isFalse);
      expect(helper.posted.expand((p) => p).where((k) => k is KeyPress && k.flags == MacKeys.command), isEmpty);

      // The tab in that folder shows another conversation (the owner's own session there).
      console.recentText = (pid) => ['Refactor the parser into two files'];
      helper.screens['/dev/ttys002'] = '$rule\n❯ \n$rule\n';
      expect(await console.typeMessage(250, 'hello'), TypeOutcome.notTyped);
      expect(helper.posted.expand((p) => p).whereType<TextStep>(), isEmpty);

      // It shows this session's words: typed.
      helper.screens['/dev/ttys002'] = '❯ Refactor the parser into two\n  files\n$rule\n❯ \n$rule\n';
      expect(await console.typeMessage(250, 'hello'), TypeOutcome.sent);
      final paste = helper.sends.lastWhere((x) => x.steps.any((k) => k is TextStep));
      expect(paste.proof, [proofText('Refactor the parser into two files')]);
    });

    test('a_tab_split_into_panes_is_never_picked_by_folder', () async {
      helper.overridden.add('/dev/ttys002');
      cwds[250] = '/work/b';
      warpDbOut = '1\t1\t/work/a\t0\n1\t2\t/work/b\t0\n1\t2\t/work/c\t0\n';
      console.recentText = (pid) => ['screen two of the session'];
      helper.screens['/dev/ttys002'] = 'screen two of the session';
      expect(await console.bringForward(250), isFalse);
      expect(MacTerminalConsole.parseWarpTabs(warpDbOut).map((t) => t.panes), [1, 2]);
    });

    test('tab_keys_past_the_eighth_tab', () {
      List<String> args(int index, int count) => MacTerminalConsole.tabKeys(index, count).map((k) => k.arg).toList();
      final cmd = MacKeys.command;
      final next = 'k:${MacKeys.rightBracket}:${MacKeys.command | MacKeys.shift}';
      expect(args(0, 3), ['k:${MacTerminalConsole.digitKeys[0]}:$cmd']);
      expect(args(7, 12), ['k:${MacTerminalConsole.digitKeys[7]}:$cmd']);
      // Cmd-9 is the last tab, not the ninth.
      expect(args(8, 9), ['k:${MacTerminalConsole.digitKeys[8]}:$cmd']);
      expect(args(9, 12), ['k:${MacTerminalConsole.digitKeys[7]}:$cmd', next, next]);
    });

    test('a_dialog_after_the_paste_in_warp_gets_no_enter', () async {
      helper.screens['/dev/ttys001'] = 'Do you want to proceed?\n❯ 1. Yes\n  2. No\nEsc to cancel\n';
      expect(await console.typeMessage(230, 'hello'), TypeOutcome.dialog);
      expect(helper.posted.expand((p) => p).map((k) => k.arg), isNot(contains('k:${MacKeys.enter}')));
    });
  });

  test('warp_tabs_from_its_database', () {
    final tabs = MacTerminalConsole.parseWarpTabs('1\t4\t/a\t1\n1\t4\t/a2\t1\n1\t9\t/b\t1\n2\t3\t/c\t0\nbad\n');
    expect(tabs.map((t) => '${t.window}:${t.index}:${t.cwd}:${t.active}').toList(), ['1:0:/a:1', '1:1:/b:1', '2:0:/c:0']);
  });

  test('terminal_app_window_command', () {
    const l = TerminalLaunch(cwd: "/w/it's here", executable: '/bin/claude', args: ['-n', 'my task'], environment: {});
    expect(terminalAppCommand(l), r"cd '/w/it'\''s here' && '/bin/claude' '-n' 'my task'");
    expect(terminalAppCommand(l, extraEnv: {'CLAUDE_CONFIG_DIR': '/c d'}),
        r"cd '/w/it'\''s here' && env CLAUDE_CONFIG_DIR='/c d' '/bin/claude' '-n' 'my task'");
    const closing = TerminalLaunch(cwd: '/w', executable: 'claude', args: [], environment: {}, keepOpen: false);
    expect(terminalAppCommand(closing), "cd '/w' && 'claude'; exit");
  });

  test('helper_output_parsing', () {
    expect(MacHelper.parseWindows('[{"title":"A","text":"x"}]')!.single.title, 'A');
    expect(MacHelper.parseWindows('error not-trusted'), isNull);
    expect(MacHelper.fileName, startsWith('perch-mac-helper-'));
  });

  group('long_messages', () {
    test('text_goes_in_chunks_of_up_to_20_units_with_control_characters_alone', () {
      // 10,000 characters: 500 key events, not 10,000.
      expect(TextStep('a' * 10000).events(20), 500);
      // The paste's ESC sequences and line breaks go one per event.
      expect(TextStep(MacTerminalConsole.pasteOf('ab\ncd')).events(20), 1 + 1 + 1 + 1 + 1 + 1);
      expect(TextStep('abc').events(1), 3);
      // A character outside the BMP is never split.
      expect(TextStep('😀' * 11).events(20), 2);
    });

    test('the_time_limit_grows_with_the_text_and_10000_characters_fit', () {
      final steps = [TextStep(MacTerminalConsole.pasteOf('x' * 10000))];
      final limit = MacHelper.postTimeout(steps);
      expect(limit, greaterThan(const Duration(seconds: 20)));
      // At 6 ms per event the helper needs about 3 s for it.
      expect(TextStep(MacTerminalConsole.pasteOf('x' * 10000)).events(20) * 6, lessThan(4000));
      expect(MacHelper.postTimeout(const [KeyPress(MacKeys.enter)]), const Duration(milliseconds: 20025));
    });

    test('post_sends_the_chunk_size_first_and_a_scaled_time_limit', () async {
      final calls = <(List<String>, Duration)>[];
      // No compiler run: pretend the helper exists.
      final dir = Directory.systemTemp.createTempSync('perch_helper_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final shipped = File('${dir.path}/${MacHelper.fileName}')..writeAsStringSync('');
      final h2 = MacHelper(binDir: dir.path, prebuiltDirs: [dir.path], timedRun: (exe, args, timeout) async {
        calls.add((args, timeout));
        return (exitCode: 0, stdout: 'ok\n');
      });
      expect(shipped.existsSync(), isTrue);
      expect(await h2.postSteps(1, [TextStep('x' * 4000)]), PostResult.ok);
      expect(calls.single.$1.sublist(0, 3), ['post', '1', 'c:20']);
      expect(calls.single.$2, MacHelper.postTimeout([TextStep('x' * 4000)]));
    });

    test('warp_gets_20_units_per_key_event_as_checked_live', () async {
      // Checked live on 2026-12-07 (Warp, Claude Code 2.1.337): accents, emoji with skin
      // tones and flags, a combining accent, a numbered list and messages of 2,800 and
      // 10,000 characters all arrived exactly at 20 units per event.
      final calls = <(List<String>, Duration)>[];
      final dir = Directory.systemTemp.createTempSync('perch_helper_');
      addTearDown(() => dir.deleteSync(recursive: true));
      File('${dir.path}/${MacHelper.fileName}').writeAsStringSync('');
      final h2 = MacHelper(binDir: dir.path, prebuiltDirs: [dir.path], timedRun: (exe, args, timeout) async {
        calls.add((args, timeout));
        return (exitCode: 0, stdout: '{"result":"ok","posted":1}\n');
      });
      expect(h2.warpTextChunk, 20);
      final steps = [TextStep('x' * 400)];
      await h2.send(1, MacSend(steps: steps));
      final spec = jsonDecode(utf8.decode(base64Decode(calls.single.$1[2]))) as Map<String, dynamic>;
      expect((spec['steps'] as List).first, 'c:20');
      expect(calls.single.$2, MacHelper.postTimeout(steps, chunk: 20) + const Duration(milliseconds: 2000));
      // Terminal.app keeps 20 per event.
      calls.clear();
      await h2.postSteps(1, steps);
      expect(calls.single.$1[2], 'c:20');
    });

    test('a_helper_that_stopped_part_way_is_partial_and_one_that_posted_nothing_is_none', () {
      expect(MacHelper.parsePost((exitCode: 0, stdout: 'ok\n')), PostResult.ok);
      expect(MacHelper.parsePost((exitCode: 1, stdout: 'error not-trusted posted=0\n')), PostResult.none);
      expect(MacHelper.parsePost((exitCode: 1, stdout: 'error event posted=17\n')), PostResult.partial);
      // Killed at its time limit: partial only when it had started posting keys.
      expect(MacHelper.parsePost((exitCode: -1, stdout: 'posting\nerror timeout')), PostResult.partial);
      expect(MacHelper.parsePost((exitCode: -1, stdout: 'error timeout')), PostResult.none);
      expect(MacHelper.parsePost((exitCode: 0, stdout: 'posting\nok\n')), PostResult.ok);
      expect(MacHelper.parsePost(null), PostResult.none);
    });

    test('a_send_killed_before_its_first_key_posted_nothing', () {
      // The marker watch or the proof read can be slow: nothing typed, the inbox may deliver.
      expect(MacHelper.parseSend((exitCode: -1, stdout: 'error timeout')), (outcome: MacSendOutcome.failed, posted: 0));
      expect(MacHelper.parseSend((exitCode: -1, stdout: 'posting\nerror timeout')), (outcome: MacSendOutcome.failed, posted: 1));
      expect(MacHelper.parseSend((exitCode: 0, stdout: 'posting\n{"result":"ok","posted":3}\n')), (outcome: MacSendOutcome.ok, posted: 3));
      expect(MacHelper.parseSend((exitCode: 0, stdout: '{"result":"owner-active","posted":0}\n')),
          (outcome: MacSendOutcome.ownerActive, posted: 0));
    });

    test('a_process_killed_at_its_time_limit_keeps_what_it_printed', () async {
      final r = await runProcess('/bin/sh', ['-c', 'echo posting; sleep 5'], timeout: const Duration(milliseconds: 500));
      expect(r, (exitCode: -1, stdout: 'posting\nerror timeout'));
    }, testOn: 'mac-os || linux');

    test('a_process_past_its_time_limit_is_killed', () async {
      final sw = Stopwatch()..start();
      final r = await runProcess('/bin/sleep', ['5'], timeout: const Duration(milliseconds: 200));
      expect(r, (exitCode: -1, stdout: 'error timeout'));
      expect(sw.elapsed, lessThan(const Duration(seconds: 3)));
    }, testOn: 'mac-os || linux');

    test('the_swift_source_chunks_text_and_reports_how_far_it_got', () {
      expect(helperSource, contains('func postText('));
      expect(helperSource, contains('step.hasPrefix("c:")'));
      expect(helperSource, contains('posted=\\(posted)'));
      // It says before its first key that keys are going out, flushed at once.
      expect(helperSource, contains('print("posting"); fflush(stdout)'));
    });
  });

  test('two_sessions_in_one_terminal_app_never_interleave_their_tab_switches_and_keys', () async {
    // Two Terminal.app tabs (ttys004, ttys005); the limit tracker continues both at once.
    const ps2 = '$ps  140   110 ttys005  -zsh\n  150   140 ttys005  claude\n';
    String? frontTty;
    final pastes = <(String?, String)>[];
    final h = _SlowHelper((steps) {
      for (final s in steps) {
        if (s is TextStep) pastes.add((frontTty, s.text));
      }
    });
    console = MacTerminalConsole(
        helper: h,
        available: true,
        settle: Duration.zero,
        beforeSubmit: Duration.zero,
        run: (exe, args) async {
          if (exe == '/bin/ps') return (exitCode: 0, stdout: ps2);
          await Future<void>.delayed(const Duration(milliseconds: 5));
          if (args.last == 'front') frontTty = args[args.length - 2];
          return (exitCode: 0, stdout: 'ok\n');
        });
    final a = console.typeMessage(130, 'to four');
    final b = console.typeMessage(150, 'to five');
    expect(await Future.wait([a, b]), [TypeOutcome.sent, TypeOutcome.sent]);
    expect(pastes, [
      ('/dev/ttys004', MacTerminalConsole.pasteOf('to four')),
      ('/dev/ttys005', MacTerminalConsole.pasteOf('to five')),
    ]);
  });

  test('an_enter_that_may_have_gone_out_is_never_pressed_again', () async {
    // The Enter's helper run stopped part-way: the Enter may have been posted, and a second
    // one could answer a dialog that opened meanwhile.
    final h = _SlowHelper((_) {})..results = [PostResult.ok, PostResult.partial, PostResult.ok];
    final lines = <String>[];
    console = MacTerminalConsole(
        helper: h,
        available: true,
        settle: Duration.zero,
        beforeSubmit: Duration.zero,
        log: lines.add,
        run: (exe, args) async => exe == '/bin/ps' ? (exitCode: 0, stdout: ps) : (exitCode: 0, stdout: 'ok\n'));
    expect(await console.typeMessage(130, 'hello'), TypeOutcome.typedNotSent);
    expect(h.posted.expand((p) => p).where((k) => k.arg == 'k:${MacKeys.enter}'), hasLength(1));
    expect(lines.join('\n'), contains('may have been pressed'));
  });

  test('a_pid_that_another_process_has_now_gets_no_keys', () async {
    var start = 'Fri Nov 28 10:00:00 2026';
    final lines = <String>[];
    console = MacTerminalConsole(
        helper: helper,
        available: true,
        settle: Duration.zero,
        beforeSubmit: Duration.zero,
        log: lines.add,
        run: (exe, args) async {
          if (exe == '/bin/ps' && args.contains('lstart=')) return (exitCode: 0, stdout: '$start\n');
          if (exe == '/bin/ps') return (exitCode: 0, stdout: ps);
          return (exitCode: 0, stdout: 'ok\n');
        });
    expect(await console.canOperate(130), isTrue);
    start = 'Fri Nov 28 11:30:00 2026';
    expect(await console.canOperate(130), isFalse);
    expect(await console.typeMessage(130, 'hi'), TypeOutcome.notTyped);
    expect(helper.posted, isEmpty);
    expect(lines.first, contains('another process'));
  });
}
