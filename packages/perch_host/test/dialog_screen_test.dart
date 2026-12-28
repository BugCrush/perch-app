import 'dart:io';

import 'package:perch_host/src/dialog_screen.dart';
import 'package:perch_host/src/terminal_prompts.dart';
import 'package:test/test.dart';

String screen(String name) =>
    File('test${Platform.pathSeparator}fixtures${Platform.pathSeparator}screens${Platform.pathSeparator}$name')
        .readAsStringSync();

void main() {
  test('shows_dialog_for_every_dialog_and_never_at_the_input_box', () {
    // REAL, 2.1.332 Mac: a dialog of Claude Code's own that Perch has no kind for.
    expect(detectDialog(screen('auto_mode_setup_2_1_332.txt')), DialogKind.none);
    expect(showsDialog(screen('auto_mode_setup_2_1_332.txt')), isTrue);
    expect(showsDialog(screen('idle.txt')), isFalse);
    expect(showsDialog(screen('idle_after_deny.txt')), isFalse);
    final dir = Directory('test${Platform.pathSeparator}fixtures${Platform.pathSeparator}screens');
    for (final f in dir.listSync().whereType<File>()) {
      final name = f.uri.pathSegments.last;
      if (name.startsWith('idle')) continue;
      expect(showsDialog(f.readAsStringSync()), isTrue, reason: name);
    }
  });

  test('a_review_step_with_the_more_lines_marker_under_its_options_parses', () {
    // REAL, 2.1.332 Windows console: a question set taller than the window, all three steps
    // answered from the phone; the review has no footer row and Claude Code's "↑ 5 more lines"
    // stays below its options. The answerer then said "did not show the answers to submit".
    final s = screen('question_review_tall_2_1_332_windows.txt');
    expect(parseDialogOptions(s).map((o) => '${o.number} ${o.label}'), ['1 Submit answers', '2 Cancel']);
    expect(isReviewScreen(s), isTrue);
    expect(showsDialog(s), isTrue);
  });

  test('a_panel_such_as_status_counts_as_a_dialog_but_is_not_drift', () {
    // REAL (account lines replaced), 2.1.332 Windows: `/status` open. A phone message typed
    // into it vanished (no user message, no error), so the host must refuse to type.
    final s = screen('status_panel_2_1_332.txt');
    expect(showsDialog(s), isTrue);
    expect(screenDrift(s), isNull);
    expect(detectDialog(s), DialogKind.none);
    // "Esc to close" elsewhere than the last rows (scrolled away) is no panel.
    expect(showsDialog('${s.trimRight()}\n\n\n\n> \n  ? for shortcuts'), isFalse);
  });

  test('a_dialog_cut_at_the_top_with_claude_codes_more_lines_marker_still_parses', () {
    // REAL, 2.1.332 Mac, 16 rows: option 1 and the question are above "↑ 7 more lines".
    final s = screen('question_tall_2_1_332.txt');
    expect(parseDialogOptions(s).map((o) => '${o.number} ${o.label}'),
        ['2 Green', '3 Red', '4 Type something.', '5 Chat about this']);
    expect(detectDialog(s), DialogKind.question);
    // Without the marker a run that does not start at 1 is not a dialog (as before).
    expect(parseDialogOptions(s.replaceAll('↑ 7 more lines', '')), isEmpty);
  });

  test('question_options_include_the_one_after_the_rule_and_skip_descriptions', () {
    final o = parseDialogOptions(screen('question_single.txt'));
    expect(o.map((x) => x.number), [1, 2, 3, 4]);
    expect(o.map((x) => x.label), ['Red', 'Blue', 'Type something.', 'Chat about this']);
    expect(o.map((x) => x.selected), [true, false, false, false]);
    expect(detectDialog(screen('question_single.txt')), DialogKind.question);
  });

  test('console_tick_marks_and_the_submit_row', () {
    // A Windows console window draws ticks as [√] and the cursor as >.
    final o = parseDialogOptions(screen('ms_other_ticked.txt'));
    expect(o.map((x) => x.label), ['Apple', 'Banana', 'Cherry', 'Type something', 'Chat about this']);
    expect(o.map((x) => x.checked), [true, false, true, false, null]);
    expect(detectDialog(screen('ms_other_typed.txt')), DialogKind.question);
    expect(selectedActionRow(screen('ms_other_typed.txt')), isNull);
    expect(selectedActionRow(screen('ms_other_submit_row.txt')), 'Submit');
    expect(parseDialogOptions(screen('ms_other_submit_row.txt')).where((x) => x.selected), isEmpty);
    expect(isReviewScreen(screen('ms_other_review.txt')), isTrue);
  });

  test('the_shorter_bash_permission_prompt_of_2_1_337_is_a_permission_card', () {
    // REAL, 2.1.337 Windows console: "shorter for shell commands … with the command set
    // apart" (dashed rules around it) and a new footer "Tab to amend · ctrl+x r to report…".
    final s = screen('permission_bash_2_1_337_windows.txt');
    expect(detectDialog(s), DialogKind.permission);
    expect(parseDialogOptions(s).map((o) => o.number), [1, 2, 3, 4]);
    expect(parseDialogOptions(s).last.label, 'No');
    expect(screenDrift(s), isNull);
    // REAL, 2.1.337 Terminal.app (folder replaced): the same shape on the Mac.
    final mac = screen('permission_bash_2_1_337_mac.txt');
    expect(detectDialog(mac), DialogKind.permission);
    expect(parseDialogOptions(mac).map((o) => o.number), [1, 2, 3, 4]);
    expect(parseDialogOptions(mac).last.label, 'No');
    expect(alwaysOptionOn(mac), 'Yes, and always allow access to /Users/me/projects/example from this project');
    expect(screenDrift(mac), isNull);
  });

  test('permission_options_and_kind', () {
    final s = screen('permission_create.txt');
    final o = parseDialogOptions(s);
    expect(o.map((x) => x.label).toList(), [
      'Yes',
      'Yes, and switch to accept edits (auto-approve file edits and common file commands) for this session (shift+tab)',
      'No',
    ]);
    expect(o.first.selected, isTrue);
    expect(detectDialog(s), DialogKind.permission);
  });

  test('a_numbered_list_in_the_conversation_is_not_a_dialog', () {
    final s = screen('idle.txt');
    expect(parseDialogOptions(s), isEmpty);
    expect(detectDialog(s), DialogKind.none);
    expect(detectDialog(''), DialogKind.none);
  });

  test('the_heavy_arrow_marker_counts_as_selected', () {
    const s = ' Do you want to proceed?\n   1. Yes\n ❯ 2. No\n Esc to cancel\n';
    final o = parseDialogOptions(s);
    expect(o.map((x) => x.selected), [false, true]);
    expect(detectDialog(s), DialogKind.permission);
  });

  // Real screens (sanitised) from Claude Code 2.1.323.

  test('real_trust_dialog_has_unnumbered_options', () {
    final s = screen('trust.txt');
    final o = parseDialogOptions(s);
    expect(o.map((x) => x.label), ['No, exit', 'Yes, I trust this folder']);
    expect(o.map((x) => x.selected), [true, false]);
    expect(o.every((x) => !x.numbered), isTrue);
    expect(detectDialog(s), DialogKind.trust);
  });

  test('real_2_1_358_trust_dialog_is_a_trust_card', () {
    final s = screen('trust_2_1_358_windows.txt');
    final o = parseDialogOptions(s);
    expect(o.map((x) => x.label), ['No, exit', 'Yes, I trust this folder']);
    expect(o.map((x) => x.selected), [true, false]);
    expect(detectDialog(s), DialogKind.trust);
    expect(screenDrift(s), isNull);
  });

  test('real_2_1_358_question_screens', () {
    // REAL, 2.1.358 Windows: the tab row reads "Ask  Colour ✔   Fruit   Submit", a single
    // question has "Ask · Size", and the review has no heading at all.
    const names = ['first', 'second', 'ticked', 'next_row', 'review', 'single'];
    for (final n in names) {
      final s = screen('question_${n}_2_1_358_windows.txt');
      expect(detectDialog(s), DialogKind.question, reason: n);
      expect(screenDrift(s), isNull, reason: n);
      expect(isReviewScreen(s), n == 'review', reason: n);
    }
    expect(dialogBody(screen('question_first_2_1_358_windows.txt')), ['Pick a colour?']);
    expect(dialogBody(screen('question_single_2_1_358_windows.txt')), ['Pick a size?']);
    expect(dialogBody(screen('question_review_2_1_358_windows.txt')), ['Colour:  Blue', 'Fruit:   Apple, Plum']);
    expect(parseDialogOptions(screen('question_ticked_2_1_358_windows.txt')).map((o) => o.checked), [true, false, true, false]);
    expect(selectedActionRow(screen('question_next_row_2_1_358_windows.txt')), 'Next');
    // The owner's own answer typed at the terminal is no sign that Claude Code changed.
    final typed = screen('question_single_2_1_358_windows.txt').replaceFirst('Type something else', 'Medium');
    expect(detectDialog(typed), DialogKind.question);
    expect(screenDrift(typed), isNull);
  });

  test('real_2_1_331_trust_dialog_with_the_hooks_warning_is_still_a_trust_card', () {
    final s = screen('trust_hooks_warning_2_1_331.txt');
    expect(s, contains('This folder configures hooks'));
    final o = parseDialogOptions(s);
    expect(o.map((x) => x.label), ['No, exit', 'Yes, I trust this folder']);
    expect(o.map((x) => x.selected), [true, false]);
    expect(detectDialog(s), DialogKind.trust);
    expect(screenDrift(s), isNull);
  });

  test('real_2_1_337_trust_dialog_for_a_folder_inside_a_repository_is_a_trust_card', () {
    // REAL, 2.1.337 Terminal.app (paths replaced): a folder inside a repository asks to
    // trust the whole repository.
    final s = screen('trust_in_repository_2_1_337_mac.txt');
    expect(s, contains('Saying yes trusts that whole repository'));
    final o = parseDialogOptions(s);
    expect(o.map((x) => x.label), ['No, exit', 'Yes, I trust this folder and its repository']);
    expect(o.map((x) => x.selected), [true, false]);
    expect(detectDialog(s), DialogKind.trust);
    expect(screenDrift(s), isNull);
  });

  test('real_question_set_first_second_and_review', () {
    final first = screen('question_multi_first.txt');
    expect(detectDialog(first), DialogKind.question);
    expect(parseDialogOptions(first).map((x) => x.label), ['Red', 'Blue', 'Type something.', 'Chat about this']);
    expect(dialogShows(first, 'Which color?'), isTrue);
    expect(dialogShows(first, 'Which animal?'), isFalse);
    expect(isReviewScreen(first), isFalse);

    final second = screen('question_multi_second.txt');
    expect(dialogShows(second, 'Which animal?'), isTrue);
    expect(parseDialogOptions(second).map((x) => x.label).take(2), ['Cat', 'Dog']);

    final review = screen('question_multi_review.txt');
    expect(detectDialog(review), DialogKind.question);
    expect(isReviewScreen(review), isTrue);
    expect(parseDialogOptions(review).map((x) => x.label), ['Submit answers', 'Cancel']);
  });

  test('real_multiselect_reads_check_boxes', () {
    final s = screen('multiselect.txt');
    expect(detectDialog(s), DialogKind.question);
    final o = parseDialogOptions(s);
    expect(o.map((x) => x.label), ['Apple', 'Banana', 'Cherry', 'Type something', 'Chat about this']);
    expect(o.map((x) => x.checked), [false, false, false, false, null]);
    expect(dialogShows(s, 'Which fruits?'), isTrue);
    final checked = parseDialogOptions(screen('multiselect_checked.txt'));
    expect(checked.map((x) => x.checked), [true, false, true, false, null]);
    expect(isReviewScreen(screen('multiselect_review.txt')), isTrue);
  });

  test('real_review_step_of_2_1_327_without_ready_to_submit', () {
    // Claude Code 2.1.327 dropped the "Ready to submit your answers?" line above the
    // options; the step keeps its "Review your answers" heading (REAL screen, Mac tmux).
    final s = screen('question_review_2_1_327.txt');
    expect(isReviewScreen(s), isTrue);
    expect(detectDialog(s), DialogKind.question);
    expect(screenDrift(s), isNull);
    expect(parseDialogOptions(s).map((o) => o.label), ['Submit answers', 'Cancel']);
    // A question that only mentions reviewing is not the review step.
    final notReview = s.replaceFirst('Review your answers', 'Pick something');
    expect(isReviewScreen(notReview), isFalse);
  });

  test('real_other_answer_moves_cursor_to_type_something', () {
    final chosen = parseDialogOptions(screen('question_other_chosen.txt'));
    expect(chosen.firstWhere((x) => x.selected).label, 'Type something.');
    final typed = parseDialogOptions(screen('question_other_typed.txt'));
    expect(typed.firstWhere((x) => x.selected).label, 'Medium');
  });

  test('real_plan_and_permission_and_idle', () {
    final plan = screen('plan.txt');
    expect(detectDialog(plan), DialogKind.plan);
    expect(parseDialogOptions(plan).map((x) => x.label),
        ['Yes, and use auto mode', 'Yes, manually approve edits', 'Tell Claude what to change']);
    final perm = screen('permission_real.txt');
    expect(detectDialog(perm), DialogKind.permission);
    expect(parseDialogOptions(perm).map((x) => x.number), [1, 2, 3]);
    expect(detectDialog(screen('idle_after_deny.txt')), DialogKind.none);
    expect(parseDialogOptions(screen('idle_after_deny.txt')), isEmpty);
  });

  test('real_2_1_327_exit_plan_mode_without_a_plan_is_a_plan_dialog_not_drift', () {
    final s = screen('plan_exit_no_plan_2_1_327.txt');
    expect(detectDialog(s), DialogKind.plan);
    expect(screenDrift(s), isNull);
    expect(parseDialogOptions(s).map((x) => x.label),
        ['Yes, and switch to default (ask each time) for this session', 'No']);
  });

  test('prompt_ready_only_when_the_input_box_shows_and_no_dialog', () {
    expect(isPromptReady(screen('idle_after_deny.txt')), isTrue);
    expect(isPromptReady(screen('trust.txt')), isFalse);
    expect(isPromptReady(screen('permission_real.txt')), isFalse);
    expect(isPromptReady(''), isFalse);
  });

  test('review_step_above_the_session_name_rule', () {
    final s = screen('question_review_named.txt');
    expect(isReviewScreen(s), isTrue);
    expect(detectDialog(s), DialogKind.question);
    expect(parseDialogOptions(s).map((x) => x.label), ['Submit answers', 'Cancel']);
  });

  test('only_the_last_numbered_block_is_taken', () {
    const s = '● Plan:\n  1. Alpha\n  2. Beta\n  3. Gamma\n\n Do you want to proceed?\n > 1. Yes\n   2. No\n Esc to cancel\n';
    expect(parseDialogOptions(s).map((x) => x.label), ['Yes', 'No']);
  });

  test('a_pasted_message_is_held_back_when_a_dialog_or_panel_replaced_the_box', () {
    final rule = '─' * 80;
    // The paste is in the box: Enter.
    expect(checkPasted('● Done.\n$rule\n❯ Run the tests\n$rule\n  ? for shortcuts\n', 'Run the tests'), PastedCheck.ok);
    // A permission request (or any of Claude Code's dialogs, or a panel) came up meanwhile.
    expect(checkPasted(screen('permission_real.txt'), 'Run the tests'), PastedCheck.dialog);
    expect(checkPasted(screen('auto_mode_setup_2_1_332.txt'), 'x'), PastedCheck.dialog);
    expect(checkPasted(screen('status_panel_2_1_332.txt'), 'x'), PastedCheck.dialog);
    // A hint that reads like a footer under a box that still shows is not a dialog.
    expect(checkPasted('$rule\n❯ x\n$rule\n  Esc to cancel\n', 'x'), PastedCheck.ok);
  });

  test('a_numbered_list_inside_the_input_box_is_not_a_dialog', () {
    final rule = '─' * 80;
    // The pasted message ends in a numbered list; nothing is drawn under the box.
    const msg = 'Please do these:\n1. Run the tests\n2. Fix what fails';
    final s = '● Done.\n$rule\n❯ Please do these:\n  1. Run the tests\n  2. Fix what fails\n$rule\n';
    expect(showsDialog(s), isFalse);
    expect(parseDialogOptions(s), isEmpty);
    expect(checkPasted(s, msg), PastedCheck.ok);
    expect(inputBoxText(s), 'Please do these:\n1. Run the tests\n2. Fix what fails');
    // The message starts with the list: the box's first row is "❯ 1. …".
    final s2 = '● Done.\n$rule\n❯ 1. Run the tests\n  2. Fix what fails\n$rule\n';
    expect(checkPasted(s2, '1. Run the tests\n2. Fix what fails'), PastedCheck.ok);
    // Without the closing rule under it, or with a dialog's footer, it stays a dialog.
    expect(showsDialog('● Done.\n$rule\n Do you want to proceed?\n ❯ 1. Yes\n   2. No\n'), isTrue);
  });

  test('a_hint_under_the_input_box_is_not_a_dialog_footer', () {
    // REAL, 2.1.332 Windows Terminal: a pasted message ending in a numbered list; with more
    // than one line in the box Claude Code adds "ctrl+g to edit in Notepad" to the status
    // line under it. That hint was read as a dialog's footer and the list as its options:
    // the message was typed but never sent. The same list also shows above (sent before).
    final s = screen('idle_box_list_ctrl_g_2_1_332_windows.txt');
    const msg = 'Do these, then reply with the word DONE only:\n1. Count to three silently.\n2. Think of a colour.';
    expect(parseDialogOptions(s), isEmpty);
    expect(showsDialog(s), isFalse);
    expect(isPromptReady(s), isTrue);
    expect(checkPasted(s, msg), PastedCheck.ok);
    expect(inputBoxText(s), msg);
    // REAL, 2.1.337 Terminal.app: the Mac's wording ("ctrl+g to edit in Vim"), on the mode line.
    final mac = screen('idle_box_list_ctrl_g_2_1_337_mac.txt');
    const macMsg = 'Reply OK. Notes:\n1. first item\n2. second item';
    expect(parseDialogOptions(mac), isEmpty);
    expect(showsDialog(mac), isFalse);
    expect(isPromptReady(mac), isTrue);
    expect(checkPasted(mac, macMsg), PastedCheck.ok);
    expect(inputBoxText(mac), macMsg);
    // A real dialog with that footer (no input box above it) is still one.
    final rule = '─' * 80;
    expect(showsDialog('● Plan ready.\n$rule\n Would you like to proceed?\n ❯ 1. Yes\n   2. No\n ctrl+g to edit in Notepad\n'),
        isTrue);
  });

  test('the_input_box_text_and_the_owners_unsent_draft', () {
    final rule = '─' * 80;
    String box(String inside) => '● Done.\n$rule\n$inside\n$rule\n  ? for shortcuts\n';
    expect(inputBoxText(box('❯')), '');
    expect(inputBoxText(box('❯ fix the tests')), 'fix the tests');
    expect(inputBoxText(box('❯ a long line that\n  wraps here')), 'a long line that\nwraps here');
    expect(inputBoxText(screen('permission_real.txt')), isNull, reason: 'a dialog, no box');
    expect(inputBoxText(screen('idle_after_deny.txt')), '');
    // The placeholder is not a draft; anything else is, as far as plain text can tell.
    expect(hasDraftText(box('❯ Try "refactor <filepath>"')), isFalse);
    expect(hasDraftText(box('❯')), isFalse);
    expect(hasDraftText(box('❯ half a thought')), isTrue);
    // After the paste: the message alone in the box, or after the owner's text.
    expect(checkPasted(box('❯ Run the tests'), 'Run the tests'), PastedCheck.ok);
    expect(checkPasted(box('❯ half a thoughtRun the\n  tests'), 'Run the tests'), PastedCheck.draft);
    expect(checkPasted(box('❯ notes: [Pasted text #1 +12 lines]'), 'many\nlines'), PastedCheck.draft);
    expect(checkPasted(box('❯ [Pasted text #1 +12 lines]'), 'many\nlines'), PastedCheck.ok);
    // A box drawn some other way: no guess, Enter as before.
    expect(checkPasted(box('❯ something else'), 'Run the tests'), PastedCheck.ok);
  });
}
