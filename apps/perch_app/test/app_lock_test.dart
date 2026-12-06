import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:perch_app/main.dart';
import 'package:perch_app/src/connection/machine_store.dart';
import 'package:perch_app/src/push/push_notes.dart';
import 'package:perch_app/src/state/providers.dart';
import 'package:flutter/services.dart';
import 'package:perch_app/src/connection/pair_links.dart';
import 'package:perch_app/src/ui/add_machine_screen.dart' show AddMachineScreen, qrScannerProvider;
import 'package:perch_app/src/ui/app_lock.dart';
import 'package:perch_app/src/ui/glass/widgets.dart' show GlassToggle;
import 'package:perch_app/src/ui/home_screen.dart';
import 'package:perch_app/src/ui/session_screen.dart';
import 'package:perch_protocol/perch_protocol.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fakes.dart';
import 'glass_harness.dart';
import 'push_app_test.dart' show FakePush;

class FakeAuth implements Authenticator {
  @override
  bool available = true;
  bool answer = true;
  int asked = 0;

  /// Set: the next check waits for it.
  Completer<bool>? pending;

  /// Set: reading whether the phone has a screen lock waits for it.
  Completer<void>? refreshing;
  @override
  Future<void> refresh() async => refreshing?.future;
  /// The reason the last check named.
  String? lastReason;
  @override
  Future<bool> authenticate({String reason = 'Unlock Perch'}) async {
    asked++;
    lastReason = reason;
    final p = pending;
    if (p != null) return p.future;
    return answer;
  }
}

void main() {
  late FakeChannels channels;
  late FakeAuth auth;
  late FakePush push;
  late DateTime now;

  setUp(() {
    AppLock.reset();
    channels = FakeChannels();
    auth = FakeAuth();
    push = FakePush();
    now = DateTime(2026, 11, 19, 12);
    AppLock.clock = () => now;
  });
  tearDown(AppLock.reset);

  Future<void> pumpApp(WidgetTester tester) async {
    tallPhone(tester);
    await tester.pumpWidget(ProviderScope(overrides: [
      channelFactoryProvider.overrideWithValue(channels.factory),
      pushServiceProvider.overrideWithValue(push),
      qrScannerProvider.overrideWithValue(null),
      authenticatorProvider.overrideWithValue(auth),
    ], child: const PerchApp()));
    await tester.runAsync(() => pump(50));
    await tester.pumpAndSettle();
  }

  Finder locked() => find.byKey(const ValueKey('app-locked'));

  Future<void> background(WidgetTester tester, Duration away) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    now = now.add(away);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
  }

  group('settings', () {
    test('on by default, after 5 minutes; choices are remembered', () async {
      SharedPreferences.setMockInitialValues({});
      await AppLock.load();
      expect(AppLock.enabled.value, isTrue);
      expect(AppLock.after.value, LockAfter.fiveMinutes);
      await AppLock.setEnabled(false);
      await AppLock.setAfter(LockAfter.oneMinute);
      AppLock.reset();
      await AppLock.load();
      expect(AppLock.enabled.value, isFalse);
      expect(AppLock.after.value, LockAfter.oneMinute);
    });
  });

  testWidgets('a cold start is locked and asks at once; passing opens the app', (tester) async {
    SharedPreferences.setMockInitialValues({});
    auth.pending = Completer<bool>();
    await pumpApp(tester);
    expect(locked(), findsOneWidget);
    expect(find.text('Perch is locked'), findsOneWidget);
    expect(auth.asked, 1);
    expect(AppLock.locked.value, isTrue);
    auth.pending!.complete(true);
    await tester.pumpAndSettle();
    expect(locked(), findsNothing);
    expect(find.byType(HomeScreen), findsOneWidget);
  });

  testWidgets('a failed check stays locked; Unlock asks again', (tester) async {
    SharedPreferences.setMockInitialValues({});
    auth.answer = false;
    await pumpApp(tester);
    expect(locked(), findsOneWidget);
    auth.answer = true;
    await tapKey(tester, 'unlock');
    expect(auth.asked, 2);
    expect(locked(), findsNothing);
  });

  testWidgets('back from the background: locks after the chosen time, not before', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await pumpApp(tester);
    expect(locked(), findsNothing);
    await background(tester, const Duration(minutes: 4));
    expect(locked(), findsNothing);
    expect(auth.asked, 1);
    auth.pending = Completer<bool>();
    await background(tester, const Duration(minutes: 5));
    expect(locked(), findsOneWidget);
    expect(auth.asked, 2);
    auth.pending!.complete(true);
    await tester.pumpAndSettle();
    expect(locked(), findsNothing);

    await AppLock.setAfter(LockAfter.immediately);
    auth.pending = null;
    auth.answer = false;
    await background(tester, const Duration(seconds: 1));
    expect(locked(), findsOneWidget);
  });

  testWidgets('off, or a phone without a screen lock: never locked', (tester) async {
    SharedPreferences.setMockInitialValues({AppLock.enabledKey: false});
    await AppLock.load();
    await pumpApp(tester);
    expect(locked(), findsNothing);
    await background(tester, const Duration(hours: 1));
    expect(locked(), findsNothing);
    expect(auth.asked, 0);
  });

  testWidgets('a phone without a screen lock never locks and the setting says why', (tester) async {
    SharedPreferences.setMockInitialValues({});
    auth.available = false;
    await pumpApp(tester);
    expect(locked(), findsNothing);
    await tapKey(tester, 'open-menu');
    expect(find.text('Set a screen lock on this phone to use App lock'), findsOneWidget);
  });

  testWidgets('the menu turns the lock off and picks when it locks again', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await pumpApp(tester);
    await tapKey(tester, 'open-menu');
    expect(find.text('App lock'), findsOneWidget);
    expect(find.text('Fingerprint, face or the phone\'s PIN when Perch opens'), findsOneWidget);
    await tapKey(tester, 'lock-after');
    await tester.tap(find.text('After 15 minutes').last);
    await tester.pumpAndSettle();
    expect(AppLock.after.value, LockAfter.fifteenMinutes);
    expect((await SharedPreferences.getInstance()).getString(AppLock.afterKey), 'fifteenMinutes');
    await tester.tap(find.descendant(of: find.byKey(const ValueKey('app-lock-toggle')), matching: find.byType(GlassToggle)));
    await tester.pumpAndSettle();
    expect(AppLock.enabled.value, isFalse);
    expect(find.byKey(const ValueKey('lock-after')), findsNothing);
  });

  testWidgets('a notification tap waits until the app is unlocked', (tester) async {
    SharedPreferences.setMockInitialValues({
      MachineStore.key: jsonEncode([testMachine(id: 'mid-desk', label: 'Desk').toJson()])
    });
    auth.pending = Completer<bool>();
    push.tapNotifier.value =
        const PushTap(machineId: 'mid-desk', sessionId: 's1', promptId: 'toolu_1', action: PushActions.stop);
    await pumpApp(tester);
    expect(locked(), findsOneWidget);
    channels.last.send(welcome);
    await tester.runAsync(() => pump(50));
    await tester.pumpAndSettle();
    expect(push.tapNotifier.value, isNotNull, reason: 'not taken while locked');
    expect(channels.last.messages.whereType<Interrupt>(), isEmpty);
    auth.pending!.complete(true);
    await tester.pumpAndSettle();
    await tester.runAsync(() => pump(50));
    await tester.pumpAndSettle();
    expect(push.tapNotifier.value, isNull);
    expect(find.byType(SessionScreen), findsOneWidget);
    await tester.runAsync(() => eventually(() => channels.last.messages.whereType<Interrupt>().isNotEmpty));
  });

  /// Away for [away]: the app is in the background now (call [comeBack] to return).
  void goAway(WidgetTester tester, Duration away) {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    now = now.add(away);
  }

  void comeBack(WidgetTester tester) {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  }

  /// The phone's camera hands Perch a pairing link (Android's onNewIntent).
  Future<void> cameraLink(WidgetTester tester, String link) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        PairLinks.channel.name, PairLinks.channel.codec.encodeMethodCall(MethodCall('link', link)), (_) {});
  }

  testWidgets('back after the lock time: covered at once, before the phone is asked about its screen lock',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await pumpApp(tester);
    expect(locked(), findsNothing);
    auth.refreshing = Completer<void>();
    auth.pending = Completer<bool>();
    goAway(tester, const Duration(minutes: 10));
    comeBack(tester);
    await tester.pump();
    expect(locked(), findsOneWidget, reason: 'no frame of the app shows while the phone is asked');
    auth.refreshing!.complete();
    await tester.pump();
    await tester.pump();
    expect(auth.asked, 2);
    auth.pending!.complete(true);
    await tester.pumpAndSettle();
    expect(locked(), findsNothing);
  });

  testWidgets('a pairing link that arrives before the app is back waits for the unlock', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await pumpApp(tester);
    expect(locked(), findsNothing);
    auth.pending = Completer<bool>();
    goAway(tester, const Duration(minutes: 10));
    // Android hands the link over (onNewIntent) before the app is resumed.
    await cameraLink(tester, PairingLink.parse(testLink(name: 'Camera box'))!.qrText);
    await tester.pump();
    expect(find.byType(AddMachineScreen), findsNothing, reason: 'not past the lock');
    expect(AppLock.locked.value, isTrue);
    comeBack(tester);
    await tester.pumpAndSettle();
    expect(locked(), findsOneWidget);
    expect(find.byType(AddMachineScreen), findsNothing);
    expect(push.paired, isEmpty);
    auth.pending!.complete(true);
    await tester.pumpAndSettle();
    await tester.runAsync(() => pump(50));
    await tester.pumpAndSettle();
    expect(locked(), findsNothing);
    expect(push.paired, ['mid-1'], reason: 'paired once unlocked');
  });

  testWidgets('a pairing link for a machine already saved asks before it replaces it', (tester) async {
    SharedPreferences.setMockInitialValues({
      MachineStore.key: jsonEncode([testMachine(id: 'mid-1', label: 'Desk').toJson()])
    });
    await pumpApp(tester);
    await cameraLink(tester, PairingLink.parse(testLink(id: 'mid-1', name: 'Desk'))!.qrText);
    await tester.pumpAndSettle();
    expect(find.text('Pair with Desk again?'), findsOneWidget);
    await tapButton(tester, 'Cancel');
    expect(find.byType(AddMachineScreen), findsOneWidget, reason: 'nothing paired');
    expect(push.paired, isEmpty);
    await tester.tap(button('Pair'));
    await tester.pumpAndSettle();
    expect(find.text('Pair with Desk again?'), findsOneWidget);
    await tapButton(tester, 'Pair again');
    await tester.runAsync(() => pump(50));
    await tester.pumpAndSettle();
    expect(push.paired, ['mid-1']);
    expect(find.byType(AddMachineScreen), findsNothing);
  });

  testWidgets('a resumed-session toast stays under the lock, and its Stop cannot be pressed', (tester) async {
    SharedPreferences.setMockInitialValues({
      MachineStore.key: jsonEncode([testMachine(id: 'mid-desk', label: 'Desk').toJson()])
    });
    await pumpApp(tester);
    channels.last.send(welcome);
    channels.last.send(Sessions(sessions: [summary('s1', name: 'Docs', state: SessionState.working)]));
    await tester.runAsync(() => pump(50));
    auth.pending = Completer<bool>();
    goAway(tester, const Duration(minutes: 10));
    comeBack(tester);
    await tester.pump();
    expect(locked(), findsOneWidget);
    channels.last.send(const ResumeReport(sessionId: 's1', sessionName: 'Docs', changed: true, text: 'Resumed without the subagent'));
    await tester.runAsync(() => pump(50));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 600)); // slid in
    expect(find.byKey(const ValueKey('toast-stop')), findsOneWidget);
    expect(find.byKey(const ValueKey('toast-stop')).hitTestable(), findsNothing);
    await tester.tap(find.byKey(const ValueKey('toast-stop')), warnIfMissed: false);
    await tester.runAsync(() => pump(50));
    expect(channels.last.messages.whereType<Interrupt>(), isEmpty);
    auth.pending!.complete(true);
    await tester.pump(const Duration(seconds: 16));
    await tester.pumpAndSettle();
  });
}
