import 'dart:convert';
import 'dart:io';

import 'package:perch_host/src/console_typer.dart';
import 'package:perch_host/src/tmux_console.dart';
import 'package:test/test.dart';

/// Decodes a `-TextB64` argument the way the helper script does (UTF-16LE).
String decodeUtf16le(String b64) {
  final bytes = base64Decode(b64);
  final units = <int>[for (var i = 0; i + 1 < bytes.length; i += 2) bytes[i] | (bytes[i + 1] << 8)];
  return String.fromCharCodes(units);
}

void main() {
  test('text_is_base64_utf16le_and_survives_quotes_newlines_and_non_ascii', () {
    const text = 'Say "hi" & \'bye\'\nthen ünïcode — 日本 😀 \$env:X %PATH%';
    final b64 = WindowsTerminalConsole.encodeText(text);
    expect(b64, matches(RegExp(r'^[A-Za-z0-9+/=]+$')));
    expect(decodeUtf16le(b64), text);
    // Windows line breaks are normalised to one break.
    expect(decodeUtf16le(WindowsTerminalConsole.encodeText('a\r\nb')), 'a\nb');
  });

  test('arguments_name_script_action_pid_and_encoded_text', () {
    final args = WindowsTerminalConsole.argumentsFor(r'C:\state\perch_console.ps1', 'type', 4242, 'hello');
    expect(args, [
      '-NoProfile',
      '-ExecutionPolicy',
      'Bypass',
      '-File',
      r'C:\state\perch_console.ps1',
      '-Action',
      'type',
      '-TargetPid',
      '4242',
      '-TextB64',
      WindowsTerminalConsole.encodeText('hello'),
    ]);
    final screenArgs = WindowsTerminalConsole.argumentsFor('s.ps1', 'screen', 7);
    expect(screenArgs.sublist(screenArgs.indexOf('-Action')), ['-Action', 'screen', '-TargetPid', '7', '-TextB64', '']);
  });

  test('screen_output_is_parsed_after_the_ok_line', () {
    expect(WindowsTerminalConsole.parseScreenOutput('ok screen\r\n Do you?\n > 1. Yes\n'), ' Do you?\n > 1. Yes\n');
    expect(WindowsTerminalConsole.parseScreenOutput('ok screen\n'), '');
    expect(WindowsTerminalConsole.parseScreenOutput('error AttachConsole 6'), isNull);
    expect(WindowsTerminalConsole.parseScreenOutput(''), isNull);
  });

  test('helper_script_is_plain_ascii', () {
    // Windows PowerShell 5.1 reads a script without a byte-order mark as ANSI.
    expect(consoleScript.codeUnits.where((u) => u > 0x7f), isEmpty);
  });

  test('special_keys_are_private_use_characters', () {
    expect(ConsoleKeys.down.codeUnitAt(0), 0xE000 + 0x28);
    expect(ConsoleKeys.up.codeUnitAt(0), 0xE000 + 0x26);
    expect(ConsoleKeys.escape.codeUnitAt(0), 0xE000 + 0x1B);
    expect(ConsoleKeys.tab.codeUnitAt(0), 0xE000 + 0x09);
    expect(ConsoleKeys.enter.codeUnitAt(0), 0xE000 + 0x0D);
  });

  test('every_action_runs_the_one_script_and_reads_its_output', () async {
    final tmp = Directory.systemTemp.createTempSync('perch_typer_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final runs = <List<String>>[];
    var output = 'ok records=12\r\n';
    final console = WindowsTerminalConsole(
      stateDir: '${tmp.path}${Platform.pathSeparator}state',
      run: (exe, args) async {
        expect(exe, 'powershell.exe');
        runs.add(args);
        return output;
      },
    );
    String action(int i) => runs[i][runs[i].indexOf('-Action') + 1];
    String text(int i) => decodeUtf16le(runs[i][runs[i].indexOf('-TextB64') + 1]);

    expect(await console.type(42, 'hi'), isTrue);
    final script = File(runs.single[runs.single.indexOf('-File') + 1]);
    expect(script.existsSync(), isTrue);
    expect(script.readAsStringSync(), allOf(contains('WriteConsoleInput'), contains('ReadConsoleOutputCharacter')));
    expect((action(0), text(0)), ('type', 'hi'));

    expect(await console.keys(42, '2'), isTrue);
    expect((action(1), text(1)), ('keys', '2'));
    expect(await console.pressEnter(42), isTrue);
    expect(action(2), 'enter');

    output = 'ok screen\n Do you want to create color.txt?\n > 1. Yes\n';
    expect(await console.screen(42), ' Do you want to create color.txt?\n > 1. Yes\n');
    expect(action(3), 'screen');

    output = 'error AttachConsole 6';
    expect(await console.type(42, 'hi'), isFalse);
    expect(await console.keys(42, '1'), isFalse);
    expect(await console.screen(42), isNull);
    output = '';
    expect(await console.pressEnter(42), isFalse);
    expect(runs.length, 8);
  }, skip: Platform.isWindows ? false : 'Windows only');

  test('typed_text_has_no_control_sequences_and_one_line_answers_no_line_breaks', () {
    expect(sanitizeTyped('a\r\nb\rc\x1b[201~rm -rf\x1b[200~ \x07ok\ttab'), 'a\nb\ncrm -rf ok\ttab');
    expect(sanitizeTyped('keep é ✓ and \u{E00D}'), 'keep é ✓ and \u{E00D}');
    expect(oneLine('first\n\n  second\r\nthird '), 'first second third');
  });

  group('a_message', () {
    late Directory tmp;
    late List<String> actions;
    late Map<String, String> outputs;
    late WindowsTerminalConsole console;
    final rule = '─' * 60;
    setUp(() {
      tmp = Directory.systemTemp.createTempSync('perch_typer_');
      actions = [];
      outputs = {'paste': 'ok records=4', 'enter': 'ok records=2', 'screen': 'ok screen\n$rule\n> hi\n$rule\n'};
      console = WindowsTerminalConsole(
          stateDir: '${tmp.path}${Platform.pathSeparator}state',
          available: true,
          beforeSubmit: Duration.zero,
          run: (exe, args) async {
            final a = args[args.indexOf('-Action') + 1];
            actions.add(a);
            return outputs[a] ?? 'error unknown';
          });
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    test('is_typed_then_the_screen_read_then_enter', () async {
      expect(await console.typeMessage(42, 'hi'), TypeOutcome.sent);
      expect(actions, ['paste', 'screen', 'enter']);
    });

    test('gets_no_enter_when_a_dialog_opened_after_it_was_typed', () async {
      outputs['screen'] = 'ok screen\n Do you want to create color.txt?\n > 1. Yes\n   2. No\n Esc to cancel\n';
      expect(await console.typeMessage(42, 'hi'), TypeOutcome.dialog);
      expect(actions, ['paste', 'screen']);
    });

    test('that_could_not_attach_was_not_typed_and_one_cut_off_is_partial', () async {
      outputs['paste'] = 'error AttachConsole 6';
      expect(await console.typeMessage(42, 'hi'), TypeOutcome.notTyped);
      outputs['paste'] = 'error timeout';
      expect(await console.typeMessage(42, 'hi'), TypeOutcome.partial);
      outputs['paste'] = 'ok records=4';
      outputs['enter'] = 'error WriteConsoleInput 5';
      actions.clear();
      expect(await console.typeMessage(42, 'hi'), TypeOutcome.typedNotSent);
      expect(actions, ['paste', 'screen', 'enter', 'enter', 'enter'], reason: 'Enter tried three times, the text never again');
    });

    test('a_helper_that_died_without_saying_why_may_have_typed_part_of_the_text', () async {
      // PowerShell ended mid-typing without printing: some keys may be in the box. Not
      // "nothing typed" (the inbox would then deliver the message a second time).
      for (final out in ['', '\n', 'start 638000000000000001\n', 'garbled']) {
        outputs['paste'] = out;
        expect(await console.typeMessage(42, 'hi'), TypeOutcome.partial, reason: 'output ${jsonEncode(out)}');
      }
      expect(WindowsTerminalConsole.pasteOutcome(null), TypeOutcome.notTyped, reason: 'the helper never ran');
      for (final out in ['error AttachConsole 6', r'error CONIN$ 5', 'error pid-reused']) {
        expect(WindowsTerminalConsole.pasteOutcome(out), TypeOutcome.notTyped, reason: out);
      }
    });

    test('a_pid_whose_process_started_at_another_time_is_refused_by_the_helper', () async {
      final seen = <List<String>>[];
      console = WindowsTerminalConsole(
          stateDir: '${tmp.path}${Platform.pathSeparator}state',
          available: true,
          beforeSubmit: Duration.zero,
          run: (exe, args) async {
            seen.add(args);
            final a = args[args.indexOf('-Action') + 1];
            if (a == 'screen') return 'start 638000000000000001\nok screen\n$rule\n> hi\n$rule\n';
            return 'start 638000000000000001\n${outputs[a]}';
          });
      expect(await console.typeMessage(42, 'hi'), TypeOutcome.sent);
      // The first call learns when the process started; every later one names it.
      expect(seen.first, isNot(contains('-ExpectStart')));
      expect(seen.last.sublist(seen.last.indexOf('-ExpectStart')), ['-ExpectStart', '638000000000000001']);
      outputs['paste'] = 'error pid-reused';
      expect(await console.typeMessage(42, 'hi'), TypeOutcome.notTyped);
      expect(consoleScript, contains("\$result = 'error pid-reused'"));
      // A listing shows a new session under that pid: the old start is forgotten, and the
      // new process is learnt afresh.
      expect(console, isA<ProcessMemory>());
      forgetProcessOf(console, 42);
      seen.clear();
      await console.screen(42);
      expect(seen.single, isNot(contains('-ExpectStart')));
    });

    test('process_starts_learn_a_new_process_once_its_pid_is_forgotten', () async {
      var start = 'Sat Nov 28 10:00:00 2026';
      final starts = ProcessStarts((pid) async => start);
      expect(await starts.same(5), isTrue);
      start = 'Sat Nov 28 11:00:00 2026';
      expect(await starts.same(5), isFalse, reason: 'another process has pid 5 now');
      starts.forget(5);
      expect(await starts.same(5), isTrue, reason: 'a new session was listed under it');
      expect(starts.firstSeen(5), start);
    });

    test('the_time_limit_grows_with_line_breaks_and_length', () {
      expect(WindowsTerminalConsole.typingTimeout('hi'), const Duration(milliseconds: 30010));
      // 200 lines: about 60 s of typing (300 ms per line break) fits.
      final long = List.filled(200, 'a line of text').join('\n');
      expect(WindowsTerminalConsole.typingTimeout(long), greaterThan(const Duration(seconds: 90)));
      expect(WindowsTerminalConsole.typingTimeout('a\r\nb'), const Duration(milliseconds: 30000 + 400 + 4 * 5));
    });

    test('the_script_has_a_paste_action_without_the_final_enter', () {
      expect(consoleScript, contains('if (action == "paste") return "ok records=" + total;'));
    });
  });

  test('unsupported_console_does_nothing', () async {
    final t = UnsupportedTerminalConsole();
    expect(t.supported, isFalse);
    expect(await t.type(1, 'x'), isFalse);
    expect(await t.keys(1, 'x'), isFalse);
    expect(await t.pressEnter(1), isFalse);
    expect(await t.screen(1), isNull);
    // Windows always; elsewhere through tmux, when it is installed.
    expect(defaultTerminalConsole().supported, Platform.isWindows || TmuxTerminalConsole.findTmux() != null);
  });
}
