// The pairing proof (Hello.proof): one per request to pair with a machine, kept with the
// machine until its device key arrives, so the request and the key stay with this app.
import 'package:flutter_test/flutter_test.dart';
import 'package:perch_app/src/connection/host_connection.dart';
import 'package:perch_app/src/connection/machine_store.dart';
import 'package:perch_app/src/state/providers.dart';
import 'package:perch_protocol/perch_protocol.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fakes.dart';

final List<int> deviceKey = List.generate(32, (i) => (i * 7 + 1) & 0xff);
String get deviceKeyText => base64UrlNoPad(deviceKey);

void main() {
  late FakeChannels channels;
  late List<Machine> saved;
  final conns = <HostConnection>[];

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    channels = FakeChannels();
    saved = [];
  });
  tearDown(() {
    for (final c in conns) {
      c.dispose();
    }
    conns.clear();
  });

  HostConnection make(Machine m) {
    final c = HostConnection(m,
        channelFactory: channels.factory, deviceName: 'Pixel', deviceId: 'dev-7', onMachineUpdated: saved.add);
    conns.add(c);
    return c;
  }

  /// The hello the app sent on the last connection.
  Future<Hello> helloOf(FakeHostSide h) async {
    await eventually(() => h.messages.whereType<Hello>().isNotEmpty);
    return h.messages.whereType<Hello>().first;
  }

  test('every hello asking to pair carries the same proof, across reconnects and restarts, until the key', () async {
    final c = make(testMachine());
    c.connect();
    final first = await helloOf(channels.last);
    expect(first.pairing, 2);
    final proof = first.proof;
    expect(proof, isNotNull);
    expect(base64UrlDecodeNoPad(proof!), hasLength(32));
    // Kept with the machine (and saved) before it went out.
    expect(c.machine.pairingProof, proof);
    expect(saved.last.pairingProof, proof);
    channels.last.send(const PairingPending(machineName: 'Desk'));
    await eventually(() => c.link.value == LinkState.awaitingApproval);

    // A reconnect asks with the same proof.
    c.connect();
    expect((await helloOf(channels.last)).proof, proof);

    // The app restarts: the saved machine (through the store) asks with it too.
    await MachineStore().save(saved.last);
    final reloaded = (await MachineStore().load(fresh: true)).single;
    expect(reloaded.pairingProof, proof);
    conns.remove(c);
    c.dispose();
    final again = make(reloaded)..connect();
    expect((await helloOf(channels.last)).proof, proof);

    // Allowed: the key arrives, the proof is forgotten (and saved so).
    channels.last.send(DeviceKey(key: deviceKeyText, permission: DevicePermissions.full));
    channels.last.send(welcome);
    await eventually(() => again.link.value == LinkState.online);
    expect(again.machine.deviceKey, deviceKeyText);
    expect(again.machine.pairingProof, isNull);
    expect(saved.last.deviceKey, deviceKeyText);
    expect(saved.last.pairingProof, isNull);
    expect(saved.last.toJson().containsKey('pairingProof'), isFalse);

    // With its key the device sends no proof (and the hello is encoded as before).
    channels.deviceKeys = [deviceKey];
    again.connect();
    final keyed = await helloOf(channels.last);
    expect(channels.last.usedKey, deviceKey);
    expect(keyed.proof, isNull);
    expect(channels.last.frames.first, isNot(contains('proof')));
  });

  test('a new pairing (another QR) makes a new proof; the same QR scanned again keeps it', () async {
    final c = make(testMachine());
    c.connect();
    final proof = (await helloOf(channels.last)).proof!;

    // The same link again while it still asks: the machine must see the same app.
    c.repair(testMachine());
    expect((await helloOf(channels.last)).proof, proof);
    expect(saved.last.pairingProof, proof);

    // A new pairing link (a new secret): a new request, a new proof.
    final other = List<int>.generate(32, (i) => (i * 5 + 3) & 0xff);
    channels.deviceKeys = [other]; // the fake host opens frames sealed with it
    c.repair(testMachine(secret: other));
    final fresh = (await helloOf(channels.last)).proof;
    expect(fresh, isNotNull);
    expect(fresh, isNot(proof));
    expect(c.machine.pairingProof, fresh);
    expect(saved.last.pairingProof, fresh);
  });

  test('asking to pair again after removal makes a new proof', () async {
    final keyed = testMachine().copyWith(deviceKey: deviceKeyText);
    channels.deviceKeys = [deviceKey];
    final c = make(keyed)..connect();
    expect((await helloOf(channels.last)).proof, isNull);
    channels.last.send(const ErrorMessage(code: ErrorCodes.deviceRemoved, message: 'Desk removed this device.'));
    await eventually(() => c.link.value == LinkState.removed);
    c.askToPairAgain();
    final hello = await helloOf(channels.last);
    expect(channels.last.usedKey, isNull);
    expect(hello.proof, isNotNull);
    expect(c.machine.pairingProof, hello.proof);
  });

  test('the connection keeps its live proof when a saved copy without it is handed in', () async {
    final registry = ConnectionRegistry(channelFactory: channels.factory, deviceName: 'Pixel', deviceId: 'dev-7');
    addTearDown(registry.dispose);
    final m = testMachine();
    final c = registry.of(m);
    final proof = (await helloOf(channels.last)).proof;
    expect(proof, isNotNull);
    registry.of(m.copyWith(label: 'Desk 2')); // an older saved copy, without the proof
    expect(c.machine.pairingProof, proof);
    expect(c.machine.label, 'Desk 2');
  });

  test('the machine keeps its proof through JSON and copies', () {
    final m = testMachine().copyWith(pairingProof: 'p-1');
    expect(Machine.fromJson(m.toJson())!.pairingProof, 'p-1');
    expect(m.copyWith(alias: 'x').pairingProof, 'p-1');
    expect(m.copyWith(clearPairingProof: true).pairingProof, isNull);
    expect(m.withKeys(deviceKey: deviceKeyText, pairingProof: null).pairingProof, isNull);
    expect(testMachine().toJson().containsKey('pairingProof'), isFalse);
    expect(Machine.fromJson({...testMachine().toJson(), 'pairingProof': ''})!.pairingProof, isNull);
  });
}
