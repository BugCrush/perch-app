// The link finds its way back by itself: after the phone slept (half-open sockets, a relay
// wait that never ends), when the host reconnects to the relay, and when another Perch
// machine answers at a stale LAN address. Plain tests: real time, short durations.
import 'package:flutter_test/flutter_test.dart';
import 'package:perch_app/src/connection/host_connection.dart';
import 'package:perch_app/src/connection/machine_store.dart';
import 'package:perch_protocol/perch_protocol.dart';

import 'fakes.dart';

const relay = 'https://relay.example';
const relayWelcome = Welcome(machineName: 'devbox', os: 'windows', hostVersion: '0.2.0', relayUrl: relay);
bool isRelay(Uri u) => u.scheme == 'wss';

/// Short enough for a test, long enough for the fakes to answer.
const fastWatch = LinkWatch(
    quietCheck: Duration(milliseconds: 200),
    answerWithin: Duration(milliseconds: 250),
    waitingRetry: Duration(milliseconds: 400));

void main() {
  late FakeChannels channels;
  final conns = <HostConnection>[];

  setUp(() => channels = FakeChannels()..answerProbes = true);
  tearDown(() {
    for (final c in conns) {
      c.dispose();
    }
    conns.clear();
  });

  HostConnection make(
      {List<String> lan = const ['192.168.1.20:8787'],
      String? relayUrl,
      LinkWatch? watch,
      Machine? machine,
      Duration resetHintAfter = const Duration(minutes: 20)}) {
    final c = HostConnection(machine ?? testMachine(lan: lan, relayUrl: relayUrl),
        channelFactory: channels.factory,
        deviceId: 'dev-7',
        lanTimeout: const Duration(milliseconds: 100),
        relayTimeout: const Duration(milliseconds: 500),
        watch: watch,
        resetHintAfter: resetHintAfter);
    conns.add(c);
    return c;
  }

  int relaySockets() => channels.hosts.where((h) => isRelay(h.uri)).length;

  group('after the phone slept', () {
    test('a relay wait whose socket went half-open is noticed and started again', () async {
      // Found 2026-11-28: the relay said hostOffline, the phone slept, the socket died without
      // a close; no hostOnline ever came and nothing retried: offline until the app was killed.
      channels.modeFor = (u) => isRelay(u) ? FakeMode.silent : FakeMode.refuse;
      final c = make(relayUrl: relay, watch: fastWatch)..connect();
      await eventually(() => relaySockets() == 1);
      channels.lastTo('wss://').sendRaw('{"t":"hostOffline"}');
      await eventually(() => c.link.value == LinkState.offline);
      channels.lastTo('wss://').dead = true; // asleep: no pong, no close
      channels.modeFor = (u) => isRelay(u) ? FakeMode.host : FakeMode.refuse;
      await eventually(() => relaySockets() == 2, timeout: const Duration(seconds: 3));
      channels.lastTo('wss://').send(relayWelcome);
      await eventually(() => c.link.value == LinkState.online);
    });

    test('coming back to the foreground while offline reconnects at once', () async {
      channels.modeFor = (u) => isRelay(u) ? FakeMode.silent : FakeMode.refuse;
      final c = make(relayUrl: relay)..connect(); // no watch: only the resume can help
      await eventually(() => relaySockets() == 1);
      channels.lastTo('wss://').sendRaw('{"t":"hostOffline"}');
      await eventually(() => c.link.value == LinkState.offline);
      channels.lastTo('wss://').dead = true;
      channels.modeFor = (u) => isRelay(u) ? FakeMode.host : FakeMode.refuse;
      await pump(300);
      expect(relaySockets(), 1); // waiting for hostOnline, which never comes
      c.appInForeground = false;
      c.appInForeground = true;
      await eventually(() => relaySockets() == 2, timeout: const Duration(seconds: 2));
      channels.lastTo('wss://').send(relayWelcome);
      await eventually(() => c.link.value == LinkState.online);
    });

    test('a half-open LAN link is found by the quiet check and replaced', () async {
      final c = make(watch: fastWatch)..connect();
      channels.last.send(welcome);
      await eventually(() => c.link.value == LinkState.online);
      final first = channels.last;
      first.dead = true;
      await eventually(() => channels.hosts.length == 2, timeout: const Duration(seconds: 3));
      expect(first.closedByClient, isTrue);
      channels.last.send(welcome);
      await eventually(() => c.link.value == LinkState.online);
    });

    test('a half-open relay link is found by its ping and replaced', () async {
      channels.modeFor = (u) => isRelay(u) ? FakeMode.host : FakeMode.refuse;
      final c = make(relayUrl: relay, watch: fastWatch)..connect();
      await eventually(() => relaySockets() == 1);
      channels.lastTo('wss://').send(relayWelcome);
      await eventually(() => c.link.value == LinkState.online);
      channels.lastTo('wss://').dead = true;
      await eventually(() => relaySockets() == 2, timeout: const Duration(seconds: 3));
    });

    test('on resume a link that looks online is checked at once', () async {
      final c = make(watch: const LinkWatch(
              quietCheck: Duration(hours: 1), answerWithin: Duration(milliseconds: 250), waitingRetry: Duration(hours: 1)))
        ..connect();
      channels.last.send(welcome);
      await eventually(() => c.link.value == LinkState.online);
      c.appInForeground = false;
      channels.last.dead = true;
      await pump(50);
      c.appInForeground = true;
      await eventually(() => channels.hosts.length == 2, timeout: const Duration(seconds: 2));
    });

    test('a live link answers its checks and stays as it is', () async {
      channels.modeFor = (u) => isRelay(u) ? FakeMode.host : FakeMode.refuse;
      final viaRelay = make(relayUrl: relay, watch: fastWatch)..connect();
      final lan = make(watch: fastWatch);
      await eventually(() => relaySockets() == 1);
      channels.lastTo('wss://').send(relayWelcome);
      channels.modeFor = (_) => FakeMode.host;
      lan.connect();
      channels.last.send(welcome);
      await eventually(() => viaRelay.link.value == LinkState.online && lan.link.value == LinkState.online);
      final n = channels.hosts.length;
      await pump(1200);
      expect(channels.hosts.length, n);
      expect(viaRelay.link.value, LinkState.online);
      expect(lan.link.value, LinkState.online);
      expect(channels.lastTo('wss://').raw.whereType<String>(), contains('ping'));
      expect(channels.lastTo('ws://').messages.whereType<ListDevices>(), isNotEmpty);
    });

    test('nothing is checked in the background', () async {
      final c = make(watch: fastWatch)..connect();
      channels.last.send(welcome);
      await eventually(() => c.link.value == LinkState.online);
      c.appInForeground = false;
      await pump(800);
      expect(channels.last.messages.whereType<ListDevices>(), isEmpty);
      expect(channels.hosts.length, 1);
    });

    test('a handshake without a welcome does not wait forever', () async {
      final c = make(watch: fastWatch)..connect();
      await eventually(() => channels.last.session != null && channels.last.messages.isNotEmpty);
      expect(c.link.value, LinkState.connecting); // the host never says welcome
      await eventually(() => channels.hosts.length == 2, timeout: const Duration(seconds: 3));
    });
  });

  group('the host reconnected to the relay', () {
    test('hostOnline on the link in use starts a new handshake', () async {
      // The host lost this device's channel with its old relay socket: an idle phone stayed
      // "online" and got nothing.
      channels.modeFor = (u) => isRelay(u) ? FakeMode.host : FakeMode.refuse;
      final c = make(relayUrl: relay)..connect();
      await eventually(() => relaySockets() == 1);
      channels.lastTo('wss://').send(relayWelcome);
      await eventually(() => c.link.value == LinkState.online);
      channels.lastTo('wss://').sendRaw('{"t":"hostOnline"}');
      await eventually(() => relaySockets() == 2);
      expect(channels.hosts.where(isRelaySide).first.closedByClient, isTrue);
      final again = channels.lastTo('wss://');
      again.send(relayWelcome);
      await eventually(() => again.messages.whereType<Hello>().isNotEmpty);
      await eventually(() => c.link.value == LinkState.online);
    });
  });

  group('another machine at a LAN address', () {
    test('the relay is tried and the device stays paired', () async {
      final keyed = testMachine(relayUrl: relay).copyWith(deviceKey: base64UrlNoPad(List.filled(32, 7)));
      channels.modeFor = (u) => isRelay(u) ? FakeMode.host : FakeMode.otherMachine;
      channels.deviceKeys = [List.filled(32, 7)];
      final c = make(machine: keyed)..connect();
      await eventually(() => relaySockets() == 1);
      expect(c.link.value, isNot(anyOf(LinkState.removed, LinkState.needsPairing)));
      channels.lastTo('wss://').send(relayWelcome);
      await eventually(() => c.link.value == LinkState.online);
      expect(c.machine.deviceKey, keyed.deviceKey);
    });

    test('without a relay it keeps trying and says what it found', () async {
      final keyed = testMachine().copyWith(deviceKey: base64UrlNoPad(List.filled(32, 7)));
      channels.modeFor = (_) => FakeMode.otherMachine;
      final c = make(machine: keyed)..connect();
      await eventually(() => c.link.value == LinkState.offline);
      expect(c.lastError.value, contains('another Perch machine'));
      await eventually(() => channels.hosts.length == 2, timeout: const Duration(seconds: 3));
      expect(c.link.value, isNot(anyOf(LinkState.removed, LinkState.needsPairing)));
      expect(c.machine.deviceKey, keyed.deviceKey);
    });

    test('a relay waiting for a machine that the LAN says is gone hints at a reset', () async {
      channels.modeFor = (u) => isRelay(u) ? FakeMode.silent : FakeMode.otherMachine;
      final c = make(relayUrl: relay)..connect();
      await eventually(() => relaySockets() == 1);
      channels.lastTo('wss://').sendRaw('{"t":"hostOffline"}');
      await eventually(() => c.link.value == LinkState.offline);
      expect(c.lastError.value, contains('pair again'));
    });
  });

  group('a LAN address that only fakes the handshake', () {
    // Review L4: any listener at a saved LAN address that answered 18 bytes won the LAN try
    // (and the probe while on the relay); its first data frame then failed, again and again,
    // and the relay was never used. A LAN address counts once a frame the host sealed opens.
    test('the relay is used when the LAN answers the handshake and then nothing', () async {
      channels.modeFor = (u) => isRelay(u) ? FakeMode.host : FakeMode.fakeServerHello;
      final c = make(relayUrl: relay)..connect();
      final lan = channels.last;
      await eventually(() => relaySockets() == 1);
      await eventually(() => lan.closedByClient);
      expect(c.route.value, isNot(LinkRoute.lan));
      channels.lastTo('wss://').send(relayWelcome);
      await eventually(() => c.link.value == LinkState.online);
      expect(c.route.value, LinkRoute.relay);
    });

    test('the relay is used at once when the LAN answers with frames that do not open', () async {
      channels
        ..impostorReplies = true
        ..modeFor = (u) => isRelay(u) ? FakeMode.host : FakeMode.fakeServerHello;
      final c = HostConnection(testMachine(relayUrl: relay),
          channelFactory: channels.factory, deviceId: 'dev-7', lanTimeout: const Duration(seconds: 30));
      conns.add(c);
      c.connect();
      await eventually(() => relaySockets() == 1, timeout: const Duration(seconds: 2));
      channels.lastTo('wss://').send(relayWelcome);
      await eventually(() => c.link.value == LinkState.online);
      expect(c.route.value, LinkRoute.relay);
      // It keeps the device's key and pairing: the address proved nothing either way.
      expect(c.link.value, isNot(anyOf(LinkState.removed, LinkState.needsPairing)));
    });

    test('on the relay, a probe that only fakes the handshake does not take the link', () async {
      channels.modeFor = (u) => isRelay(u) ? FakeMode.host : FakeMode.silent;
      final c = HostConnection(testMachine(relayUrl: relay),
          channelFactory: channels.factory,
          deviceId: 'dev-7',
          lanTimeout: const Duration(milliseconds: 100),
          lanRetryInterval: const Duration(milliseconds: 200));
      conns.add(c);
      c.connect();
      await eventually(() => relaySockets() == 1);
      final viaRelay = channels.lastTo('wss://')..send(relayWelcome);
      await eventually(() => c.link.value == LinkState.online);
      channels.modeFor = (u) => isRelay(u) ? FakeMode.host : FakeMode.fakeServerHello;
      final before = channels.hosts.length;
      await eventually(() => channels.hosts.length >= before + 3, timeout: const Duration(seconds: 3));
      expect(channels.hosts.skip(before).where((h) => !isRelay(h.uri)).length, greaterThanOrEqualTo(3));
      expect(c.route.value, LinkRoute.relay);
      expect(c.link.value, LinkState.online);
      expect(viaRelay.closedByClient, isFalse);
      expect(relaySockets(), 1);
      // The relay link still works.
      viaRelay.send(Sessions(sessions: [summary('s1')]));
      await eventually(() => c.sessions.value.isNotEmpty);
    });

    test('without a relay it is not online and keeps trying', () async {
      channels.modeFor = (_) => FakeMode.fakeServerHello;
      final c = make()..connect();
      await eventually(() => c.link.value == LinkState.offline);
      expect(c.route.value, isNull);
      await eventually(() => channels.hosts.length == 2, timeout: const Duration(seconds: 3));
      expect(c.link.value, isNot(LinkState.online));
    });

    test('of two answering LAN addresses only one is asked at a time', () async {
      // Two hellos of one device asking to pair would take the request from each other.
      final c = make(lan: const ['192.168.1.20:8787', '10.0.0.9:8787'])..connect();
      await eventually(() => channels.hosts.any((h) => h.messages.isNotEmpty));
      await pump(30);
      expect(channels.hosts.where((h) => h.messages.isNotEmpty).length, 1);
      final asked = channels.hosts.firstWhere((h) => h.messages.isNotEmpty);
      asked.send(welcome);
      await eventually(() => c.link.value == LinkState.online);
      final other = channels.hosts.firstWhere((h) => !identical(h, asked));
      await eventually(() => other.closedByClient);
      expect(other.messages, isEmpty);
    });

    test('when the address asked first fails, the next one that finished the handshake is asked', () async {
      channels.modeFor = (u) => u.host == '192.168.1.20' ? FakeMode.fakeServerHello : FakeMode.host;
      channels.impostorReplies = true;
      final c = HostConnection(testMachine(lan: const ['192.168.1.20:8787', '10.0.0.9:8787']),
          channelFactory: channels.factory, deviceId: 'dev-7', lanTimeout: const Duration(seconds: 5));
      conns.add(c);
      c.connect();
      final real = channels.lastTo('ws://10.0.0.9');
      await eventually(() => real.messages.whereType<Hello>().isNotEmpty, timeout: const Duration(seconds: 2));
      real.send(welcome);
      await eventually(() => c.link.value == LinkState.online);
      expect(c.route.value, LinkRoute.lan);
    });
  });

  group('a long relay wait', () {
    test('after a while it hints that the machine may have been reset', () async {
      // After forget-devices the machine has a new id: the relay waits for the old one forever.
      channels.modeFor = (u) => isRelay(u) ? FakeMode.silent : FakeMode.refuse;
      final c = make(relayUrl: relay, watch: fastWatch, resetHintAfter: const Duration(milliseconds: 600))..connect();
      void offlineAgain() {
        final r = channels.lastTo('wss://');
        if (!r.raw.contains('hostOffline sent')) {
          r.raw.add('hostOffline sent');
          r.sendRaw('{"t":"hostOffline"}');
        }
      }

      await eventually(() => relaySockets() == 1);
      offlineAgain();
      await eventually(() => c.link.value == LinkState.offline);
      expect(c.lastError.value, 'The machine is not connected to the relay.');
      await eventually(() {
        offlineAgain(); // every new try hears the same
        return c.lastError.value?.contains('pair again') ?? false;
      }, timeout: const Duration(seconds: 4));
      expect(c.link.value, LinkState.offline);
    });
  });
}

bool isRelaySide(FakeHostSide h) => isRelay(h.uri);
