import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:perch_app/src/connection/host_connection.dart';
import 'package:perch_app/src/connection/machine_store.dart';
import 'package:perch_app/src/push/push_notes.dart';
import 'package:perch_app/src/push/push_registrar.dart';
import 'package:perch_app/src/state/session_prefs.dart';
import 'package:perch_protocol/perch_protocol.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fakes.dart';

class FakeSink implements NotificationSink {
  final shown = <({int id, String title, String body, String payload})>[];
  final buttons = <List<PushButton>>[];
  final cancelled = <int>[];
  @override
  Future<void> show(
      {required int id,
      required String title,
      required String body,
      required String payload,
      List<PushButton> buttons = const []}) async {
    shown.add((id: id, title: title, body: body, payload: payload));
    this.buttons.add(buttons);
  }
  @override
  Future<void> cancel(int id) async => cancelled.add(id);
}

void main() {
  test('a removed machine\'s notifications are told apart by their payload', () {
    final mine = const PushTap(machineId: 'mid-desk', sessionId: 's1').encode();
    final other = const PushTap(machineId: 'mid-other', sessionId: 's1').encode();
    expect(notificationIsFor(mine, 'mid-desk'), isTrue);
    expect(notificationIsFor(other, 'mid-desk'), isFalse);
    expect(notificationIsFor(null, 'mid-desk'), isFalse);
    expect(notificationIsFor('not json', 'mid-desk'), isFalse);
  });

  final desk = testMachine(id: 'mid-desk', label: 'Desk', relayUrl: 'https://relay.example');
  final laptop = testMachine(id: 'mid-laptop', label: 'Laptop', secret: List.filled(32, 7));

  String sealed(Machine m, PushNote note) => sealPush(m.secretBytes!, m.id, note);

  group('incoming push', () {
    test('opens with the machine it names and shows one notification per session', () async {
      final sink = FakeSink();
      const note = PushNote(
          title: 'Desk',
          body: 'Fix login: asked a question',
          machineId: 'mid-desk',
          sessionId: 's1',
          kind: PushKinds.question,
          promptId: 'toolu_1');
      final got = await handlePushData({'m': 'mid-desk', 'p': sealed(desk, note), 'w': '0'}, [laptop, desk], sink);
      expect(got?.body, 'Fix login: asked a question');
      expect(sink.shown.single.title, 'Desk');
      expect(sink.shown.single.body, 'Fix login: asked a question');
      expect(sink.shown.single.id, notificationIdFor('mid-desk', 's1'));
      expect(PushTap.decode(sink.shown.single.payload),
          const PushTap(machineId: 'mid-desk', sessionId: 's1', promptId: 'toolu_1'));

      // A newer one for the same session replaces it (same id).
      await handlePushData(
          {'m': 'mid-desk', 'p': sealed(desk, const PushNote(title: 'Desk', body: 'Fix login: finished', machineId: 'mid-desk', sessionId: 's1', kind: PushKinds.finished))},
          [desk],
          sink);
      expect(sink.shown.map((s) => s.id).toSet(), {notificationIdFor('mid-desk', 's1')});
    });

    test('a notification sealed with this device\'s own key opens; so does one sealed with the pairing secret', () async {
      final key = List.generate(32, (i) => (i * 5 + 3) & 0xff);
      final keyed = desk.copyWith(deviceKey: base64UrlNoPad(key));
      final sink = FakeSink();
      const note = PushNote(
          title: 'Desk', body: 'Fix login: finished', machineId: 'mid-desk', sessionId: 's1', kind: PushKinds.finished);
      expect(await handlePushData({'m': 'mid-desk', 'p': sealPush(key, 'mid-desk', note)}, [keyed], sink), isNotNull);
      expect(await handlePushData({'m': 'mid-desk', 'p': sealed(desk, note)}, [keyed], sink), isNotNull);
      expect(await handlePushData({'m': 'mid-desk', 'p': sealPush(key, 'mid-desk', note)}, [desk], sink), isNull,
          reason: 'without the key it cannot be read');
      expect(sink.shown, hasLength(2));
    });

    test('the title is this device\'s alias for the machine, else the host\'s name', () async {
      final sink = FakeSink();
      const note = PushNote(
          title: 'Desk', body: 'Fix login: finished', machineId: 'mid-desk', sessionId: 's1', kind: PushKinds.finished);
      final renamed = desk.copyWith(alias: 'Big rig');
      await handlePushData({'m': 'mid-desk', 'p': sealed(desk, note)}, [renamed], sink);
      expect(sink.shown.last.title, 'Big rig');
      await handlePushData({'m': 'mid-desk', 'p': sealed(desk, note)}, [desk], sink);
      expect(sink.shown.last.title, 'Desk');
      // A note without a title: the saved own name.
      const untitled =
          PushNote(body: 'Fix login: finished', machineId: 'mid-desk', sessionId: 's1', kind: PushKinds.finished);
      await handlePushData({'m': 'mid-desk', 'p': sealed(desk, untitled)}, [desk], sink);
      expect(sink.shown.last.title, 'Desk');
    });

    test('the background handler reads the alias saved by the app', () async {
      SharedPreferences.setMockInitialValues({});
      await MachineStore().save(desk.copyWith(alias: 'Big rig'));
      final sink = FakeSink();
      const note = PushNote(
          title: 'Desk', body: 'Fix login: finished', machineId: 'mid-desk', sessionId: 's1', kind: PushKinds.finished);
      await showPushFromStore({'m': 'mid-desk', 'p': sealed(desk, note)}, sink);
      expect(sink.shown.single.title, 'Big rig');
    });

    test('a session muted on this phone shows nothing, also in the background handler; withdrawals still go', () async {
      SharedPreferences.setMockInitialValues({});
      await MachineStore().save(desk);
      final prefs = SessionPrefs();
      await prefs.mute('mid-desk', 's1');
      final sink = FakeSink();
      const note = PushNote(
          title: 'Desk', body: 'Fix login: finished', machineId: 'mid-desk', sessionId: 's1', kind: PushKinds.finished);
      expect(await showPushFromStore({'m': 'mid-desk', 'p': sealed(desk, note)}, sink), isNull);
      expect(sink.shown, isEmpty);
      // Another session, and the same session id on another machine, are not muted.
      const other = PushNote(
          title: 'Desk', body: 'Docs: finished', machineId: 'mid-desk', sessionId: 's2', kind: PushKinds.finished);
      await showPushFromStore({'m': 'mid-desk', 'p': sealed(desk, other)}, sink);
      expect(sink.shown.single.body, 'Docs: finished');
      const w = PushNote(machineId: 'mid-desk', sessionId: 's1', kind: PushKinds.withdraw);
      await showPushFromStore({'m': 'mid-desk', 'p': sealed(desk, w)}, sink);
      expect(sink.cancelled, [notificationIdFor('mid-desk', 's1')]);

      await prefs.unmute('mid-desk', 's1');
      await showPushFromStore({'m': 'mid-desk', 'p': sealed(desk, note)}, sink);
      expect(sink.shown.last.body, 'Fix login: finished');
    });

    test('a session muted under the id it had before it moved stays muted', () async {
      SharedPreferences.setMockInitialValues({});
      await MachineStore().save(desk);
      final prefs = SessionPrefs();
      await prefs.mute('mid-desk', 's1');
      final sink = FakeSink();
      const moved = PushNote(
          title: 'Desk',
          body: 'Fix login: finished',
          machineId: 'mid-desk',
          sessionId: 'pid:42',
          kind: PushKinds.finished,
          formerIds: {
            'pid:42': ['s1']
          });
      expect(await showPushFromStore({'m': 'mid-desk', 'p': sealed(desk, moved)}, sink), isNull);
      expect(sink.shown, isEmpty);
    });

    test('a withdraw cancels that session\'s notification', () async {
      final sink = FakeSink();
      const w = PushNote(machineId: 'mid-desk', sessionId: 's1', kind: PushKinds.withdraw);
      await handlePushData({'m': 'mid-desk', 'p': sealed(desk, w), 'w': '1'}, [desk], sink);
      expect(sink.cancelled, [notificationIdFor('mid-desk', 's1')]);
      expect(sink.shown, isEmpty);
    });

    test('a payload that does not open is dropped silently', () async {
      final sink = FakeSink();
      const note = PushNote(title: 'x', body: 'y', machineId: 'mid-desk', sessionId: 's1', kind: PushKinds.question);
      // Sealed with another machine's secret, for an unknown machine, garbage, missing fields.
      expect(await handlePushData({'m': 'mid-desk', 'p': sealed(laptop, note)}, [desk], sink), isNull);
      expect(await handlePushData({'m': 'mid-other', 'p': sealed(desk, note)}, [desk], sink), isNull);
      expect(await handlePushData({'m': 'mid-desk', 'p': 'Zm9v'}, [desk], sink), isNull);
      expect(await handlePushData({'p': sealed(desk, note)}, [desk], sink), isNull);
      // The relay's flag alone cannot withdraw anything.
      expect((await handlePushData({'m': 'mid-desk', 'p': sealed(desk, note), 'w': '1'}, [desk], sink))?.kind,
          PushKinds.question);
      expect(sink.cancelled, isEmpty);
      expect(sink.shown, hasLength(1));
    });

    test('notification ids differ by machine and session and fit in 31 bits', () {
      final ids = {
        notificationIdFor('a', 's1'),
        notificationIdFor('a', 's2'),
        notificationIdFor('b', 's1'),
      };
      expect(ids, hasLength(3));
      for (final id in ids) {
        expect(id, inInclusiveRange(0, 0x7fffffff));
      }
      expect(notificationIdFor('a', 's1'), notificationIdFor('a', 's1'));
      expect(PushTap.decode('nonsense'), isNull);
      expect(PushTap.decode(null), isNull);
    });
  });

  group('a button the background could not send', () {
    final pressed = DateTime.utc(2026, 11, 28, 9);
    final stop = PushTap(
        machineId: 'mid-desk', sessionId: 's1', action: PushActions.stop, atMs: pressed.millisecondsSinceEpoch);

    test('keeps the time it was pressed', () {
      expect(PushTap.decode(stop.encode()), stop);
      expect(PushTap.decode(stop.encode())!.atMs, pressed.millisecondsSinceEpoch);
      expect(const PushTap(machineId: 'm', sessionId: 's').withAction(PushActions.stop, atMs: 5).atMs, 5);
    });

    test('is sent while fresh, dropped when stale, and a failure is said', () async {
      final channels = FakeChannels();
      final c = HostConnection(testMachine(id: 'mid-desk'), channelFactory: channels.factory);
      addTearDown(c.dispose);
      // Hours later: not sent at all.
      final late = await sendTappedAction(c, stop, now: pressed.add(const Duration(hours: 3)));
      expect(late, TappedAction.expired);
      expect(channels.hosts, isEmpty);
      expect(tappedActionNote(late, stop), contains('too long ago'));
      // A minute later: sent once online.
      final fresh = sendTappedAction(c, stop, now: pressed.add(const Duration(minutes: 1)));
      await eventually(() => channels.hosts.isNotEmpty);
      channels.last.send(welcome);
      expect(await fresh, TappedAction.sent);
      expect(tappedActionNote(TappedAction.sent, stop), isNull);
      await eventually(() => channels.last.messages.whereType<Interrupt>().isNotEmpty);
      // The machine cannot be reached in time: said, not swallowed.
      channels.modeFor = (_) => FakeMode.silent;
      final offline = HostConnection(testMachine(id: 'mid-desk'),
          channelFactory: channels.factory, lanTimeout: const Duration(milliseconds: 50));
      addTearDown(offline.dispose);
      final failed = await sendTappedAction(offline, stop,
          now: pressed.add(const Duration(minutes: 1)), within: const Duration(milliseconds: 200));
      expect(failed, TappedAction.failed);
      expect(tappedActionNote(failed, stop), contains("Couldn't reach"));
      // A plain tap sends nothing.
      expect(await sendTappedAction(c, const PushTap(machineId: 'mid-desk', sessionId: 's1')), TappedAction.none);
    });
  });

  group('push token registration', () {
    test('posts the token to each machine with a relay, with the device token, once', () async {
      final calls = <({Uri uri, Map<String, String> headers, String body})>[];
      final r = PushRegistrar(
          deviceId: 'dev-7',
          post: (uri, headers, body) async {
            calls.add((uri: uri, headers: headers, body: body));
            return 200;
          });
      await r.sync([desk, laptop], 'fcm-token-1');
      expect(calls, hasLength(1), reason: 'the laptop has no relay');
      expect(calls.single.uri.toString(), 'https://relay.example/m/mid-desk/devices/dev-7/push-token');
      expect(calls.single.headers['Authorization'], 'Bearer ${relayDeviceToken(desk.secretBytes!)}');
      expect(jsonDecode(calls.single.body), {'token': 'fcm-token-1'});

      await r.sync([desk], 'fcm-token-1');
      expect(calls, hasLength(1));
      await r.sync([desk], 'fcm-token-2');
      expect(calls, hasLength(2));

      await r.unregister(desk);
      expect(jsonDecode(calls.last.body), {'token': null});
    });

    test('a failed registration is tried again next time', () async {
      var status = 503;
      var n = 0;
      final r = PushRegistrar(
          deviceId: 'dev-7',
          post: (uri, headers, body) async {
            n++;
            return status;
          });
      expect(await r.register(desk, 't'), isFalse);
      status = 200;
      expect(await r.register(desk, 't'), isTrue);
      expect(await r.register(desk, 't'), isTrue);
      expect(n, 2);
    });
  });
}
