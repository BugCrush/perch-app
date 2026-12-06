import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:perch_app/src/connection/host_connection.dart';
import 'package:perch_app/src/ui/conversation.dart';
import 'package:perch_app/src/ui/conversation_image.dart';
import 'package:perch_app/src/ui/glass/mosaic.dart';
import 'package:perch_app/src/ui/labels.dart';
import 'package:perch_app/src/ui/session_screen.dart';
import 'package:perch_protocol/perch_protocol.dart';

import 'fakes.dart';
import 'glass_harness.dart';

/// A PNG's height (from its IHDR chunk).
int pngHeight(Uint8List png) => ByteData.sublistView(png).getUint32(20);
int pngWidth(Uint8List png) => ByteData.sublistView(png).getUint32(16);

List<Widget> userMessages(int n) => [for (var i = 1; i <= n; i++) EventView(UserMessage('msg $i', seq: i))];

ConversationShot shotOf(List<Widget> items) =>
    ConversationShot(title: 'Fix login', machine: 'Desk', date: '28 Nov 2026, 14:05 IST', items: items);

/// Pumps frames and lets real time pass (pictures are made on other threads) until [f]
/// completes.
Future<T> drive<T>(WidgetTester tester, Future<T> f, {int maxRounds = 600}) async {
  var done = false;
  late T value;
  Object? error;
  f.then((v) {
    value = v;
    done = true;
  }, onError: (Object e) {
    error = e;
    done = true;
  });
  for (var i = 0; i < maxRounds && !done; i++) {
    await tester.pump(const Duration(milliseconds: 16));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 2)));
  }
  if (error != null) throw error!;
  expect(done, isTrue, reason: 'the picture was not finished');
  return value;
}

/// A plain screen to draw over; returns its context.
Future<BuildContext> host(WidgetTester tester) async {
  late BuildContext ctx;
  await tester.pumpWidget(glassApp(Scaffold(body: Builder(builder: (c) {
    ctx = c;
    return const SizedBox.expand();
  }))));
  return ctx;
}

Future<List<SharedImage>?> render(WidgetTester tester, List<Widget> items,
    {ShotProgress? progress, int maxPixels = maxPartPixels, double width = 240}) async {
  final ctx = await host(tester);
  return drive(tester,
      renderConversationImages(ctx, shotOf(items), progress: progress, width: width, pixelRatio: 1, maxPixels: maxPixels));
}

/// The colour of pixel ([x], [y]) of [png].
Future<Color> pixel(WidgetTester tester, Uint8List png, int x, int y) async {
  final c = (await tester.runAsync(() async {
    final codec = await ui.instantiateImageCodec(png);
    final frame = await codec.getNextFrame();
    final data = await frame.image.toByteData(format: ui.ImageByteFormat.rawRgba);
    final w = frame.image.width;
    frame.image.dispose();
    codec.dispose();
    final o = (y * w + x) * 4;
    final b = data!.buffer.asUint8List();
    return Color.fromARGB(b[o + 3], b[o], b[o + 1], b[o + 2]);
  }))!;
  return c;
}

void main() {
  group('splitBetween', () {
    final items = [for (var i = 0; i < 10; i++) (top: i * 100.0, bottom: i * 100.0 + 80)];

    test('cuts only between items, each part at most the limit', () {
      final parts = splitBetween(items, 1000, 350);
      expect(parts.length, greaterThan(1));
      expect(parts.first.top, 0);
      expect(parts.last.bottom, 1000);
      for (var i = 0; i < parts.length; i++) {
        expect(parts[i].bottom - parts[i].top, lessThanOrEqualTo(350));
        if (i > 0) {
          expect(parts[i].top, parts[i - 1].bottom);
          expect(items.map((it) => it.top), contains(parts[i].top), reason: 'cut at the top of an item');
        }
      }
    });

    test('one part when it fits; an item taller than the limit is cut on its own', () {
      expect(splitBetween(items, 1000, 2000), [(top: 0.0, bottom: 1000.0)]);
      final tall = [(top: 0.0, bottom: 50.0), (top: 60.0, bottom: 1060.0), (top: 1070.0, bottom: 1100.0)];
      final parts = splitBetween(tall, 1100, 400);
      expect(parts.first, (top: 0.0, bottom: 60.0));
      for (final p in parts) {
        expect(p.bottom - p.top, lessThanOrEqualTo(400));
      }
      expect(parts.last.bottom, 1100);
    });
  });

  test('file names are numbered for parts', () {
    expect(shotFileName('Fix login!'), 'perch-fix-login.png');
    expect(shotFileName('Fix login', part: 2, count: 3), 'perch-fix-login-2-of-3.png');
    expect(shotFileName('***'), 'perch-conversation.png');
  });

  test('watch-only devices may share too', () {
    final s = summary('s1', name: 'Fix login');
    expect(sessionMenuItems(s, pinned: false, muted: false, control: false, shareImage: true),
        contains(SessionMenuItem.shareImage));
    expect(sessionMenuItems(s, pinned: false, muted: false, shareImage: true), contains(SessionMenuItem.shareImage));
    expect(sessionMenuItems(s, pinned: false, muted: false), isNot(contains(SessionMenuItem.shareImage)),
        reason: 'only the open conversation offers it');
  });

  testWidgets('the picture grows with the number of messages', (tester) async {
    final few = (await render(tester, userMessages(3)))!;
    final many = (await render(tester, userMessages(30)))!;
    expect(few, hasLength(1));
    expect(many, hasLength(1));
    expect(pngWidth(few.single.png), 240);
    expect(few.single.height, pngHeight(few.single.png));
    expect(pngHeight(many.single.png), greaterThan(pngHeight(few.single.png) + 27 * 20));
    expect(many.single.name, 'perch-fix-login.png');
    // The overlay copy is gone again.
    await tester.pump();
    expect(find.text('msg 1'), findsNothing);
    expect(find.text('Shared from Perch'), findsNothing);
  });

  testWidgets('a long conversation is cut between messages into numbered parts', (tester) async {
    final parts = (await render(tester, userMessages(40), maxPixels: 600))!;
    expect(parts.length, greaterThan(1));
    for (var i = 0; i < parts.length; i++) {
      expect(parts[i].name, 'perch-fix-login-${i + 1}-of-${parts.length}.png');
      expect(pngHeight(parts[i].png), lessThanOrEqualTo(601));
    }
    // All together hold every message: as tall as one picture plus the parts' bands.
    final whole = (await render(tester, userMessages(40)))!.single;
    final sum = parts.fold<int>(0, (a, p) => a + p.height);
    expect(sum, closeTo(whole.height + parts.length * partBandHeight, parts.length * 2));
  });

  testWidgets('the dark theme draws a dark picture', (tester) async {
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
    final light = (await render(tester, userMessages(2), width: 120))!.single;
    expect(G.dark, isFalse);
    final lightPanel = G.panel;
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    final dark = (await render(tester, userMessages(2), width: 120))!.single;
    expect(G.dark, isTrue);
    // The left margin of the picture is the reading background.
    final l = await pixel(tester, light.png, 4, light.height ~/ 2);
    final d = await pixel(tester, dark.png, 4, dark.height ~/ 2);
    expect(l, lightPanel);
    expect(d, G.panel);
    expect(d.computeLuminance(), lessThan(l.computeLuminance()));
  });

  testWidgets('cancel stops it and removes the copy', (tester) async {
    final progress = ShotProgress();
    final ctx = await host(tester);
    final f = renderConversationImages(ctx, shotOf(userMessages(200)), progress: progress, width: 200, pixelRatio: 1);
    var result = <SharedImage>[];
    var done = false;
    f.then((v) {
      result = v ?? const [];
      done = v == null;
    });
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.text('msg 1'), findsOneWidget, reason: 'being laid out off screen');
    expect(progress.fraction, greaterThan(0));
    expect(progress.fraction, lessThan(0.7));
    progress.cancel();
    for (var i = 0; i < 5 && !done; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(done, isTrue);
    expect(result, isEmpty);
    await tester.pump();
    expect(find.text('msg 1'), findsNothing);
  });

  group('in a conversation', () {
    late FakeChannels channels;
    late HostConnection conn;
    final shared = <List<SharedImage>>[];
    setUp(() {
      channels = FakeChannels();
      shared.clear();
      shareImages = (images, {required subject}) async => shared.add(images);
    });
    tearDown(() => conn.dispose());

    Future<void> open(WidgetTester tester, List<ConversationEvent> events) async {
      conn = HostConnection(testMachine(id: 'm', label: 'Desk', lan: ['10.0.0.1:8787']), channelFactory: channels.factory);
      conn.connect();
      channels.last.send(welcome);
      channels.last.send(Sessions(sessions: [summary('s1', name: 'Fix login')]));
      await tester.runAsync(() => eventually(() => conn.link.value == LinkState.online && conn.sessions.value.isNotEmpty));
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 2.625;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(glassApp(SessionScreen(connection: conn, sessionId: 's1')));
      await tester.runAsync(() => eventually(() => channels.last.messages.whereType<Subscribe>().isNotEmpty));
      channels.last.send(Events(sessionId: 's1', events: events, hasEarlier: false));
      await tester.runAsync(() => pump(30));
      await tester.pumpAndSettle();
    }

    /// Up to the picture, where the menu orb is.
    Future<void> openMenu(WidgetTester tester) async {
      await tester.fling(find.byType(CustomScrollView), const Offset(0, 40000), 30000);
      await tester.pumpAndSettle();
      await tapKey(tester, 'session-menu-button');
    }

    List<ConversationEvent> messages(int n) => [for (var i = 1; i <= n; i++) UserMessage('msg $i', seq: i)];

    testWidgets('Share as image draws every loaded message, also those off screen, and shares it', (tester) async {
      await open(tester, messages(80));
      // The list shows the newest; the oldest are not built.
      expect(find.text('msg 80'), findsOneWidget);
      expect(find.text('msg 1'), findsNothing);
      await openMenu(tester);
      expect(find.text('Share as image'), findsOneWidget);
      await tester.tap(find.text('Share as image'));
      await drive(tester, Future.doWhile(() async {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        return shared.isEmpty;
      }));
      await tester.pumpAndSettle();
      final images = shared.single;
      final screenHeight = 2340 / 2.625;
      final total = images.fold<int>(0, (a, i) => a + pngHeight(i.png));
      // 80 messages at least 26 logical pixels each (and the gaps), at the phone's ratio.
      expect(total, greaterThan(80 * 26 * 2.625));
      expect(total, greaterThan(screenHeight * 2.625 * 2));
      expect(pngWidth(images.first.png), (1080 / 2.625 * 2.625).round());
      expect(find.text('Making the picture'), findsNothing, reason: 'the sheet closed');
      expect(find.text('Shared from Perch'), findsNothing, reason: 'the off-screen copy is gone');
    });

    testWidgets("the sheet's Cancel stops it: nothing is shared", (tester) async {
      await open(tester, messages(200));
      await openMenu(tester);
      await tester.tap(find.text('Share as image'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Making the picture'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('shot-cancel')));
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 2)));
      }
      await tester.pumpAndSettle();
      expect(find.text('Making the picture'), findsNothing);
      expect(find.text('Shared from Perch'), findsNothing, reason: 'the off-screen copy is gone');
      expect(find.text('msg 200'), findsNothing, reason: 'the off-screen copy is gone (the list shows the top)');
      expect(shared, isEmpty);
    });
  });
}
