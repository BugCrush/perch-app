// Per-device relay tokens in the app: with its device key the app reaches the relay with its
// own token once the relay asks for it (4033), and goes back to the shared token when the own
// one is refused (an older relay, or a relay whose machine registered nothing). Older relays
// and hosts never ask, so nothing changes there.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:perch_app/src/connection/host_connection.dart';
import 'package:perch_app/src/connection/machine_store.dart';
import 'package:perch_app/src/push/push_registrar.dart';
import 'package:perch_protocol/perch_protocol.dart';

import 'fakes.dart';

// Synthetic.
final List<int> deviceKey = List.generate(32, (i) => (i * 11 + 5) & 0xff);
final List<int> newDeviceKey = List.generate(32, (i) => (i * 13 + 2) & 0xff);
const relay = 'https://relay.example';
const relayWelcome = Welcome(machineName: 'devbox', os: 'macos', hostVersion: '1.2.0', relayUrl: relay);

bool isRelay(Uri u) => u.scheme == 'wss';
String get sharedToken => relayDeviceToken(testSecret);
String ownToken([List<int>? key]) => relayOwnDeviceToken(key ?? deviceKey);
String? tokenOf(FakeHostSide h) => h.uri.queryParameters['t'];

/// Answers the app's hello with a welcome (after the hello: the fake host learns which key
/// the app uses from its first frame).
Future<void> welcomeOn(FakeHostSide h) async {
  await eventually(() => h.messages.whereType<Hello>().isNotEmpty);
  h.send(relayWelcome);
}

Machine keyedMachine({String? ownTokenRelay}) => testMachine(lan: const [], relayUrl: relay)
    .copyWith(deviceKey: base64UrlNoPad(deviceKey), ownTokenRelay: ownTokenRelay);

void main() {
  late FakeChannels channels;
  late List<Machine> saved;
  HostConnection? made;

  HostConnection make(Machine m) => made = HostConnection(m,
      channelFactory: channels.factory,
      deviceId: 'dev-7',
      deviceName: 'Pixel',
      lanTimeout: const Duration(milliseconds: 50),
      onMachineUpdated: saved.add);

  setUp(() {
    channels = FakeChannels()..deviceKeys = [deviceKey];
    saved = [];
  });
  tearDown(() {
    made?.dispose();
    made = null;
  });

  test('the own token comes from the device key, and only for the relay that asked for it', () {
    expect(ownToken(), isNot(sharedToken));
    expect(ownToken(), isNot(base64UrlNoPad(deviceKey)));
    final m = keyedMachine();
    expect(m.usesOwnRelayToken, isFalse);
    expect(m.relayToken, sharedToken);
    final asked = keyedMachine(ownTokenRelay: relay);
    expect(asked.usesOwnRelayToken, isTrue);
    expect(asked.relayToken, ownToken());
    // Another relay now (the host moved): the shared token there.
    expect(asked.copyWith(relayUrl: 'https://other.example').usesOwnRelayToken, isFalse);
    // No key (asking to pair): never the own token.
    expect(testMachine(relayUrl: relay).copyWith(ownTokenRelay: relay).relayToken, sharedToken);
    // Kept with the machine.
    expect(Machine.fromJson(jsonDecode(jsonEncode(asked.toJson())))!.ownTokenRelay, relay);
    expect(keyedMachine().toJson(), isNot(contains('ownTokenRelay')));
  });

  group('new app', () {
    test('old relay or nothing registered: the shared token, as before; the hello says it could use its own', () async {
      make(keyedMachine()).connect();
      await eventually(() => channels.hosts.isNotEmpty);
      expect(tokenOf(channels.last), sharedToken);
      await welcomeOn(channels.last);
      await eventually(() => made!.link.value == LinkState.online);
      final hello = channels.last.messages.whereType<Hello>().single;
      expect(hello.relayToken, isTrue);
      // The notification kinds a 1.1.0 app did not show: this app shows them (the drift note).
      expect(hello.pushKinds, contains(PushKinds.drift));
      expect(made!.machine.ownTokenRelay, isNull);
      expect(channels.hosts, hasLength(1));
    });

    test('new relay with its token registered: 4033 to the shared token, at once again with its own, remembered', () async {
      channels.closeWithFor = (u) => isRelay(u) && u.queryParameters['t'] == sharedToken ? 4033 : null;
      make(keyedMachine()).connect();
      await eventually(() => channels.hosts.length == 2);
      expect(tokenOf(channels.hosts.first), sharedToken);
      expect(tokenOf(channels.last), ownToken());
      await welcomeOn(channels.last);
      await eventually(() => made!.link.value == LinkState.online);
      expect(made!.route.value, LinkRoute.relay);
      expect(made!.machine.ownTokenRelay, relay);
      expect(saved.last.ownTokenRelay, relay);

      // The next connection starts with its own token.
      final again = HostConnection(saved.last,
          channelFactory: channels.factory, deviceId: 'dev-7', lanTimeout: const Duration(milliseconds: 50));
      addTearDown(again.dispose);
      final before = channels.hosts.length;
      again.connect();
      await eventually(() => channels.hosts.length == before + 1);
      expect(tokenOf(channels.last), ownToken());
    });

    test('its own token refused (an older relay now, or the registration gone): back to the shared token', () async {
      channels.modeFor = (u) => isRelay(u) && u.queryParameters['t'] == ownToken() ? FakeMode.refuse : FakeMode.host;
      make(keyedMachine(ownTokenRelay: relay)).connect();
      await eventually(() => channels.hosts.isNotEmpty);
      expect(tokenOf(channels.hosts.first), ownToken());
      await eventually(() => made!.machine.ownTokenRelay == null);
      await eventually(() => channels.hosts.length == 2, timeout: const Duration(seconds: 5));
      expect(tokenOf(channels.last), sharedToken);
      await welcomeOn(channels.last);
      await eventually(() => made!.link.value == LinkState.online);
    });

    test('both tokens refused: no fast loop between them', () async {
      channels.closeWithFor = (u) => isRelay(u) && u.queryParameters['t'] == sharedToken ? 4033 : null;
      channels.modeFor = (u) => isRelay(u) && u.queryParameters['t'] == ownToken() ? FakeMode.refuse : FakeMode.host;
      make(keyedMachine()).connect();
      await pump(800);
      // shared (4033), own at once (refused), then the usual back-off (1 s first).
      expect(channels.hosts.length, lessThanOrEqualTo(3));
      expect(made!.link.value, isNot(LinkState.online));
    });

    test('4034: the machine removed this device', () async {
      channels.closeWithFor = (u) => isRelay(u) ? 4034 : null;
      make(keyedMachine(ownTokenRelay: relay)).connect();
      await eventually(() => made!.link.value == LinkState.removed);
      expect(made!.lastError.value, contains('removed this device'));
      final n = channels.hosts.length;
      await pump(1500);
      expect(channels.hosts.length, n, reason: 'no retry loop');
    });

    test('a new key (allowed again): the shared token until the relay asks again', () async {
      make(keyedMachine(ownTokenRelay: relay)).connect();
      await eventually(() => channels.hosts.isNotEmpty);
      await welcomeOn(channels.last);
      await eventually(() => made!.link.value == LinkState.online);
      channels.last.send(DeviceKey(key: base64UrlNoPad(newDeviceKey), permission: DevicePermissions.full));
      await eventually(() => made!.machine.deviceKey == base64UrlNoPad(newDeviceKey));
      expect(made!.machine.ownTokenRelay, isNull);
      expect(made!.machine.relayToken, sharedToken);
    });
  });

  test('asking to pair (no key): the shared token, and the hello does not offer an own token', () async {
    channels.deviceKeys = [];
    make(testMachine(lan: const [], relayUrl: relay)).connect();
    await eventually(() => channels.hosts.isNotEmpty);
    expect(tokenOf(channels.last), sharedToken);
    channels.last.send(const PairingPending(machineName: 'devbox'));
    await eventually(() => channels.last.messages.whereType<Hello>().isNotEmpty);
    expect(channels.last.messages.whereType<Hello>().single.relayToken, isFalse);
  });

  test('a removed id asking to pair again over the relay (4034) is told to use the same network', () async {
    channels.deviceKeys = [];
    channels.closeWithFor = (u) => isRelay(u) ? 4034 : null;
    make(testMachine(lan: const [], relayUrl: relay)).connect();
    await eventually(() => made!.link.value == LinkState.removed);
    expect(made!.lastError.value, contains('same network'));
  });

  group('push token registration', () {
    late List<String> auth;
    late int Function(String token) answer;
    PushRegistrar registrar() => PushRegistrar(
        deviceId: 'dev-7',
        post: (uri, headers, body) async {
          final t = headers['Authorization']!.substring('Bearer '.length);
          auth.add(t == sharedToken ? 'shared' : (t == ownToken() ? 'own' : 'other'));
          return answer(t);
        });
    setUp(() {
      auth = [];
      answer = (_) => 200;
    });

    test('the token the relay asked for; nothing else when it is taken', () async {
      expect(await registrar().register(keyedMachine(ownTokenRelay: relay), 'fcm'), isTrue);
      expect(auth, ['own']);
      auth.clear();
      expect(await registrar().register(keyedMachine(), 'fcm'), isTrue);
      expect(auth, ['shared']);
    });

    test('refused with one, once more with the other (the relay asked since, or is an older one)', () async {
      answer = (t) => t == sharedToken ? 403 : 200;
      expect(await registrar().register(keyedMachine(), 'fcm'), isTrue);
      expect(auth, ['shared', 'own']);
      auth.clear();
      answer = (t) => t == ownToken() ? 403 : 200;
      final r = registrar();
      expect(await r.register(keyedMachine(ownTokenRelay: relay), 'fcm'), isTrue);
      expect(auth, ['own', 'shared']);
      auth.clear();
      await r.unregister(keyedMachine(ownTokenRelay: relay));
      expect(auth, ['own', 'shared']);
    });

    test('without a key there is no other token to try', () async {
      answer = (_) => 403;
      expect(await registrar().register(testMachine(relayUrl: relay), 'fcm'), isFalse);
      expect(auth, ['shared']);
    });
  });
}
