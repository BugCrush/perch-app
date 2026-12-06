// Pairing a machine again keeps its connection object: screens that hold it stay valid.
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:perch_app/src/connection/host_connection.dart';
import 'package:perch_app/src/state/providers.dart';
import 'package:perch_protocol/perch_protocol.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fakes.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('pairing the same machine again keeps the connection and starts it over', () async {
    final channels = FakeChannels();
    final container = ProviderContainer(overrides: [channelFactoryProvider.overrideWithValue(channels.factory)]);
    addTearDown(container.dispose);
    final machines = container.read(machinesProvider.notifier);
    final link = PairingLink(name: 'Desk', machineId: 'mid-1', secret: Uint8List.fromList(testSecret), lan: const [
      '192.168.1.20:8787'
    ]);
    final m = await machines.pair(link);
    final conn = container.read(connectionsProvider).of(m);
    channels.last.send(welcome);
    await eventually(() => conn.link.value == LinkState.online);
    final feed = conn.feed('s1');
    // The machine had given this device a key, then removed it: the owner pairs again.
    conn.machine = conn.machine.copyWith(deviceKey: base64UrlNoPad(List.filled(32, 9)));
    final opened = channels.hosts.length;

    final again = await machines.pair(link);
    final now = container.read(connectionsProvider).of(again);
    expect(identical(now, conn), isTrue);
    expect(now.machine.deviceKey, isNull); // the new pairing asks with the pairing secret
    await eventually(() => channels.hosts.length > opened);
    channels.last.send(welcome);
    await eventually(() => conn.link.value == LinkState.online);
    // Still usable: feeds and listeners of the screens that held it.
    expect(identical(conn.feed('s1'), feed), isTrue);
    await eventually(() => channels.last.messages.whereType<Subscribe>().isNotEmpty);
  });

  test('a new secret for the same machine keeps the connection too', () async {
    final channels = FakeChannels();
    final container = ProviderContainer(overrides: [channelFactoryProvider.overrideWithValue(channels.factory)]);
    addTearDown(container.dispose);
    final registry = container.read(connectionsProvider);
    final conn = registry.of(testMachine(id: 'mid-2'));
    final other = registry.of(testMachine(id: 'mid-2', secret: List.filled(32, 5)));
    expect(identical(other, conn), isTrue);
    expect(conn.machine.secretBytes, List.filled(32, 5));
  });
}
