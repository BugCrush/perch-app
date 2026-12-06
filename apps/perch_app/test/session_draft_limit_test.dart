import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:perch_app/src/connection/host_connection.dart';
import 'package:perch_app/src/ui/drafts.dart';
import 'package:perch_app/src/ui/session_screen.dart';
import 'package:perch_app/src/ui/usage_limit_card.dart';
import 'package:perch_protocol/perch_protocol.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fakes.dart';
import 'glass_harness.dart';

void main() {
  late FakeChannels channels;
  late HostConnection conn;
  var opened = false;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    Drafts.reset();
    channels = FakeChannels();
  });
  tearDown(() {
    if (opened) conn.dispose();
    opened = false;
  });

  Future<void> connect(WidgetTester tester) async {
    opened = true;
    conn = HostConnection(testMachine(id: 'm', label: 'Desk', lan: ['10.0.0.1:8787']), channelFactory: channels.factory);
    conn.connect();
    channels.last.send(welcome);
    channels.last.send(Sessions(sessions: [summary('s1', name: 'Fix login'), summary('s2', name: 'Docs')]));
    await tester.runAsync(() => eventually(() => conn.link.value == LinkState.online && conn.sessions.value.isNotEmpty));
    tallPhone(tester, height: 2340);
  }

  Future<void> open(WidgetTester tester, String sessionId) async {
    await tester.pumpWidget(glassApp(SessionScreen(key: ValueKey(sessionId), connection: conn, sessionId: sessionId)));
    await tester.runAsync(() => pump(30));
    await tester.pumpAndSettle();
  }

  Finder composer() => find.descendant(of: find.byKey(const ValueKey('composer')), matching: find.byType(TextField));
  String typed(WidgetTester tester) => tester.widget<TextField>(composer()).controller!.text;

  group('drafts', () {
    testWidgets('a message typed and not sent is still there after leaving the conversation', (tester) async {
      await connect(tester);
      await open(tester, 's1');
      await tester.enterText(composer(), 'half a thought');
      await tester.pumpWidget(glassApp(const SizedBox())); // closed: the board, another screen…
      await tester.pumpAndSettle();
      await open(tester, 's1');
      expect(typed(tester), 'half a thought');
    });

    testWidgets('each conversation keeps its own draft', (tester) async {
      await connect(tester);
      await open(tester, 's1');
      await tester.enterText(composer(), 'for s1');
      await open(tester, 's2');
      expect(typed(tester), '');
      await tester.enterText(composer(), 'for s2');
      await open(tester, 's1');
      expect(typed(tester), 'for s1');
    });

    testWidgets('sending clears the draft', (tester) async {
      await connect(tester);
      await open(tester, 's1');
      await tester.enterText(composer(), 'send me');
      await tester.tap(find.byKey(const ValueKey('send')));
      await tester.runAsync(() => pump(30));
      await tester.pumpAndSettle();
      await tester.pumpWidget(glassApp(const SizedBox()));
      await open(tester, 's1');
      expect(typed(tester), '');
    });

    test('drafts survive the app being closed (kept on the phone)', () async {
      Drafts.set('m', 's1', 'kept');
      await Drafts.flush();
      Drafts.reset();
      await Drafts.load();
      expect(Drafts.get('m', 's1'), 'kept');
      Drafts.set('m', 's1', '');
      await Drafts.flush();
      Drafts.reset();
      await Drafts.load();
      expect(Drafts.get('m', 's1'), '');
    });
  });

  group('typed into the terminal but not sent', () {
    Future<void> connectExternal(WidgetTester tester) async {
      opened = true;
      conn = HostConnection(testMachine(id: 'm', label: 'Desk', lan: ['10.0.0.1:8787']), channelFactory: channels.factory);
      conn.connect();
      channels.last.send(welcome);
      channels.last.send(Sessions(sessions: [
        summary('s1', name: 'Fix login', origin: SessionOrigin.external),
        summary('s2', name: 'Docs', origin: SessionOrigin.external),
      ]));
      await tester.runAsync(() => eventually(() => conn.link.value == LinkState.online && conn.sessions.value.isNotEmpty));
      tallPhone(tester, height: 2340);
    }

    Future<void> hostSends(WidgetTester tester, HostMessage m) async {
      channels.last.send(m);
      await tester.runAsync(() => pump(30));
      await tester.pumpAndSettle();
    }

    Future<String> send(WidgetTester tester, String text) async {
      await tester.enterText(composer(), text);
      await tester.tap(find.byKey(const ValueKey('send')));
      await tester.runAsync(() => pump(30));
      await tester.pumpAndSettle();
      return channels.last.messages.whereType<SendMessage>().last.ref!;
    }

    ErrorMessage notSent(String? ref) => ErrorMessage(
        code: ErrorCodes.typedNotSent,
        message: 'Your message was typed into the terminal on this machine but not sent: press Enter there.',
        ref: ref);

    testWidgets('the text is kept on the phone and shown, but not put back into the composer', (tester) async {
      await connectExternal(tester);
      await open(tester, 's1');
      final ref = await send(tester, 'Keep going');
      await hostSends(tester, notSent(ref));
      expect(typed(tester), isEmpty, reason: 'sending it again would type it twice');
      expect(find.byKey(const ValueKey('unsent')), findsOneWidget);
      expect(find.textContaining('Keep going'), findsOneWidget);
      expect(Drafts.unsent('m', 's1'), 'Keep going');

      // Still there after leaving the conversation.
      await tester.pumpWidget(glassApp(const SizedBox()));
      await tester.pumpAndSettle();
      await open(tester, 's1');
      expect(find.byKey(const ValueKey('unsent')), findsOneWidget);
      expect(typed(tester), isEmpty);

      // Dismissed: gone for good.
      await tester.tap(find.byKey(const ValueKey('unsent-dismiss')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('unsent')), findsNothing);
      expect(Drafts.unsent('m', 's1'), '');
    });

    testWidgets("another request's typing error does not reach this conversation", (tester) async {
      await connectExternal(tester);
      await open(tester, 's1');
      await send(tester, 'Keep going');
      // A task run or /rename elsewhere could not type: its error names its own request.
      await hostSends(tester, notSent('someoneelse1'));
      await hostSends(tester, const ErrorMessage(code: ErrorCodes.cannotType, message: 'Could not type', ref: 'someoneelse2'));
      expect(find.byKey(const ValueKey('unsent')), findsNothing);
      expect(find.text('Perch cannot type into this terminal'), findsNothing);
      expect(find.textContaining('not sent: press Enter'), findsNothing);
      expect(Drafts.unsent('m', 's1'), '');
    });

    testWidgets('an older host names no request: its errors are taken as before', (tester) async {
      await connectExternal(tester);
      await open(tester, 's1');
      await send(tester, 'Keep going');
      await hostSends(tester, notSent(null));
      expect(find.byKey(const ValueKey('unsent')), findsOneWidget);
      expect(Drafts.unsent('m', 's1'), 'Keep going');
    });
  });

  group('usage limit in the conversation', () {
    UsageLimit limit(List<String> paused) => UsageLimit(
          resetsAtMs: DateTime.now().add(const Duration(hours: 2)).millisecondsSinceEpoch,
          window: LimitWindows.fiveHour,
          choice: LimitChoices.continueWhenAvailable,
          sessions: [for (final id in paused) LimitedSession(id: id, name: id, claudeWaiting: false)],
        );

    testWidgets('a session the limit paused shows the usage-limit card in its conversation', (tester) async {
      await connect(tester);
      await open(tester, 's1');
      expect(find.byType(UsageLimitCard), findsNothing);
      channels.last.send(UsageLimitMessage(limit: limit(['s1'])));
      await tester.runAsync(() => pump(30));
      await tester.pumpAndSettle();
      expect(find.byType(UsageLimitCard), findsOneWidget);
    });

    testWidgets('a limit on another session only is not shown here', (tester) async {
      await connect(tester);
      await open(tester, 's1');
      channels.last.send(UsageLimitMessage(limit: limit(['s2'])));
      await tester.runAsync(() => pump(30));
      await tester.pumpAndSettle();
      expect(find.byType(UsageLimitCard), findsNothing);
    });
  });
}
