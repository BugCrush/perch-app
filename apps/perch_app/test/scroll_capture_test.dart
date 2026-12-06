// What Android's scrolling screenshot sees of a conversation: the semantics tree Flutter
// hands to Android's accessibility tree. One scrollable (the conversation, vertical), and
// nothing that Android would take for visible outside the screen.
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:perch_app/src/connection/host_connection.dart';
import 'package:perch_app/src/ui/conversation.dart';
import 'package:perch_app/src/ui/session_screen.dart';
import 'package:perch_protocol/perch_protocol.dart';

import 'fakes.dart';
import 'glass_harness.dart';

const _table = 'Here is a table:\n\n'
    '| Name | Value | Notes |\n'
    '|---|---|---|\n'
    '| alpha | 1 | first row with a longer note that wraps over several lines in its cell |\n'
    '| beta | 2 | second |\n'
    '| gamma | 3 | third |\n\n'
    'Done.';
const _code = 'Some code:\n\n```dart\n'
    'void main() { print("a very long line of code that does not fit on a phone screen at all, not even close"); }\n'
    '```\n\nDone.';
const _wide = 'Context Usage  claude-haiku  12.3k/200k tokens (6%)  ⛀ ⛁ ⛁ ⛁ ⛁ ⛁ ⛁ ⛁ ⛁ ⛁ ⛀ ⛀ ⛀ ⛀\n'
    '⛁ System prompt: 3.1k tokens (1.6%)  ⛁ ⛁ ⛁ ⛁ ⛁ ⛁ ⛁ ⛁ ⛁ ⛁ ⛁ ⛁ ⛁ ⛁ ⛁ ⛁ ⛁ ⛁ ⛁ ⛁ ⛁ ⛁\n'
    '⛁ System tools: 9.2k tokens (4.6%)  ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶\n'
    '⛶ Free space: 187.7k (93.8%)  ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶';

const _scrollActions = [
  SemanticsAction.scrollUp,
  SemanticsAction.scrollDown,
  SemanticsAction.scrollLeft,
  SemanticsAction.scrollRight,
];

/// A node of the semantics tree with its rect in the view's logical pixels.
typedef _Seen = ({SemanticsNode node, SemanticsData data, Rect rect});

/// The nodes Android's accessibility tree gets (it leaves out hidden nodes and everything
/// under them), with their rects on screen.
List<_Seen> _androidNodes(WidgetTester tester) {
  final root = RendererBinding.instance.renderViews.first.owner!.semanticsOwner!.rootSemanticsNode!;
  final dpr = tester.view.devicePixelRatio;
  final seen = <_Seen>[];
  void walk(SemanticsNode n, Matrix4 parent) {
    final d = n.getSemanticsData();
    if (d.flagsCollection.isHidden) return;
    final t = n.transform == null ? parent : parent.multiplied(n.transform!);
    final r = MatrixUtils.transformRect(t, n.rect);
    seen.add((node: n, data: d, rect: Rect.fromLTRB(r.left / dpr, r.top / dpr, r.right / dpr, r.bottom / dpr)));
    n.visitChildren((c) {
      walk(c, t);
      return true;
    });
  }

  walk(root, Matrix4.identity());
  return seen;
}

bool _scrolls(SemanticsData d) => _scrollActions.any(d.hasAction);

void main() {
  plainTextTests();
  group('conversation', conversationTests);
}

void conversationTests() {
  late FakeChannels channels;
  late HostConnection conn;
  setUp(() => channels = FakeChannels());
  tearDown(() => conn.dispose());

  Future<void> open(WidgetTester tester, List<ConversationEvent> special) async {
    conn = HostConnection(testMachine(id: 'm', label: 'Desk', lan: ['10.0.0.1:8787']), channelFactory: channels.factory);
    conn.connect();
    channels.last.send(welcome);
    channels.last.send(Sessions(sessions: [summary('s1', name: 'Fix login')]));
    await tester.runAsync(() => eventually(() => conn.link.value == LinkState.online && conn.sessions.value.isNotEmpty));
    tallPhone(tester, height: 2340);
    await tester.pumpWidget(glassApp(SessionScreen(connection: conn, sessionId: 's1')));
    await tester.runAsync(() => eventually(() => channels.last.messages.whereType<Subscribe>().isNotEmpty));
    var seq = 0;
    final events = <ConversationEvent>[
      for (var i = 0; i < 10; i++) AssistantText('Reply number $i\n\nwith a second paragraph to give it height', seq: ++seq),
    ];
    for (final e in special) {
      events.add(switch (e) {
        AssistantText(:final text) => AssistantText(text, seq: ++seq),
        CommandOutput(:final text) => CommandOutput(text, seq: ++seq),
        _ => e,
      });
      for (var i = 0; i < 4; i++) {
        events.add(AssistantText('Reply after $seq-$i\n\nwith a second paragraph to give it height', seq: ++seq));
      }
    }
    channels.last.send(Events(sessionId: 's1', events: events));
    await tester.runAsync(() => pump(30));
    await tester.pumpAndSettle();
  }

  testWidgets('with a table, a code block and wide command output: at every scroll position the conversation is the '
      'only scrollable node, and nothing Android sees lies outside the screen', (tester) async {
    final handle = tester.ensureSemantics();
    await open(tester, [AssistantText(_table, seq: 0), AssistantText(_code, seq: 0), CommandOutput(_wide, seq: 0)]);
    final screen = Offset.zero & tester.view.physicalSize / tester.view.devicePixelRatio;
    final pos = tester.state<ScrollableState>(find.byType(Scrollable).first).position;

    var sawTable = false;
    var sawCode = false;
    var sawWide = false;
    for (var p = pos.minScrollExtent; p <= pos.maxScrollExtent + 1; p += 90) {
      pos.jumpTo(p.clamp(pos.minScrollExtent, pos.maxScrollExtent));
      await tester.pump();
      final nodes = _androidNodes(tester);

      final scrolling = nodes.where((s) => _scrolls(s.data)).toList();
      expect(scrolling, hasLength(1), reason: 'at $p: only the conversation scrolls (${scrolling.map((s) => s.data)})');
      final list = scrolling.single.data;
      expect(list.flagsCollection.hasImplicitScrolling, isTrue);
      expect(list.hasAction(SemanticsAction.scrollLeft) || list.hasAction(SemanticsAction.scrollRight), isFalse,
          reason: 'the conversation scrolls vertically');

      for (final s in nodes) {
        expect(s.data.role, isNot(anyOf(SemanticsRole.table, SemanticsRole.row, SemanticsRole.cell)),
            reason: 'no table rows or cells (Flutter does not clip or hide them)');
        expect(screen.inflate(0.5).contains(s.rect.topLeft) && screen.inflate(0.5).contains(s.rect.bottomRight), isTrue,
            reason: 'at $p: "${s.data.label}" ${s.rect} is outside the screen $screen');
        if (s.data.label.contains('alpha, 1, first row')) sawTable = true;
        if (s.data.label.contains('a very long line of code')) sawCode = true;
        if (s.data.label.contains('System tools: 9.2k')) sawWide = true;
      }
    }
    expect(sawTable, isTrue, reason: 'the table is read as text, cell by cell');
    expect(sawCode, isTrue, reason: 'the code block is read whole');
    expect(sawWide, isTrue, reason: 'the wide command output is read whole');
    handle.dispose();
  });

  testWidgets('the code block and the wide command output still scroll sideways with a drag', (tester) async {
    await open(tester, [AssistantText(_code, seq: 0), CommandOutput(_wide, seq: 0)]);
    for (final text in ['a very long line of code', 'System tools: 9.2k']) {
      final side = find.ancestor(of: find.textContaining(text, findRichText: true), matching: find.byType(SideScroll));
      final list = find.byType(Scrollable).first;
      tester.state<ScrollableState>(list).position.jumpTo(tester.state<ScrollableState>(list).position.minScrollExtent);
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(side, 200, scrollable: list);
      await tester.pumpAndSettle();
      final scrollable = find.descendant(of: side.first, matching: find.byType(Scrollable));
      final p = tester.state<ScrollableState>(scrollable.first).position;
      expect(p.maxScrollExtent, greaterThan(0), reason: '$text is wider than the phone');
      await tester.drag(scrollable.first, const Offset(-200, 0));
      await tester.pumpAndSettle();
      expect(p.pixels, greaterThan(0), reason: 'a drag scrolls $text sideways');
    }
  });
}

void plainTextTests() {
  test('markdownPlainText reads a table cell by cell, row by row, without markup', () {
    expect(
      markdownPlainText('Intro **bold**\n\n| A | B |\n|---|---|\n| `x` | [y](https://example.com) |\n\n```\ncode\n```'),
      'Intro bold\nA, B\nx, y\ncode',
    );
  });
}
