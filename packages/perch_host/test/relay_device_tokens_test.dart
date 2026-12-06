import 'dart:async';
import 'dart:io';

import 'package:perch_host/src/host_state.dart';
import 'package:perch_host/src/relay_device_tokens.dart';
import 'package:perch_protocol/perch_protocol.dart';
import 'package:test/test.dart';

void main() {
  late Directory tmp;
  late HostState state;
  late List<String> calls;
  late Future<({int status, String body})> Function(String method, Uri uri) answer;
  late RelayDeviceTokens tokens;
  late List<Uri> dropped;

  DeviceRecord keyedDevice(String id, {bool relayToken = true}) {
    final d = state.approveDevice(id, name: 'Phone', permission: DevicePermissions.full);
    state.confirmKey(id);
    if (relayToken) state.markRelayToken(id);
    return d;
  }

  Future<void> drop(Uri uri) async => dropped.add(uri);

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('perch_rdt_');
    state = HostState.load('${tmp.path}${Platform.pathSeparator}state')..setRelay('https://relay.example');
    calls = [];
    dropped = [];
    answer = (_, _) async => (status: 200, body: '{}');
    tokens = RelayDeviceTokens(
        state: state,
        http: (method, uri, headers, body) {
          calls.add('$method ${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}');
          return answer(method, uri);
        });
  });

  tearDown(() {
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('registers only devices whose app uses its own token and that have used their key', () async {
    keyedDevice('aaaa1');
    keyedDevice('bbbb2', relayToken: false);
    state.approveDevice('cccc3', name: 'Away', permission: DevicePermissions.full).relayToken = true;
    await tokens.registerAll();
    expect(calls, ['PUT /m/${state.machineId}/devices/aaaa1/token-hash']);
  });

  test('a new relay or a new machine id registers again; a new key too', () async {
    keyedDevice('aaaa1');
    expect(await tokens.register('aaaa1'), isTrue);
    expect(await tokens.register('aaaa1'), isTrue);
    expect(calls, hasLength(1));
    state.setRelay('https://other-relay.example');
    expect(tokens.registered('aaaa1'), isFalse);
    await tokens.registerAll();
    expect(calls, hasLength(2));
    keyedDevice('aaaa1'); // approved again: a new key
    expect(tokens.registered('aaaa1'), isFalse);
    await tokens.register('aaaa1');
    expect(calls, hasLength(3));
  });

  test('a failed request is tried again later; an older relay (404) is asked again only after a reconnect', () async {
    keyedDevice('aaaa1');
    answer = (_, _) async => throw const SocketException('no network');
    expect(await tokens.register('aaaa1'), isFalse);
    answer = (_, _) async => (status: 404, body: '{"error":"notFound"}');
    expect(await tokens.register('aaaa1'), isFalse);
    expect(await tokens.register('aaaa1'), isFalse);
    expect(calls, hasLength(2), reason: 'a 404 is remembered for the run');
    answer = (_, _) async => (status: 200, body: '{}');
    await tokens.registerAll();
    expect(calls, hasLength(3));
    expect(tokens.registered('aaaa1'), isTrue);
  });

  test('no relay: nothing is sent', () async {
    state.setRelay(null);
    keyedDevice('aaaa1');
    expect(await tokens.register('aaaa1'), isFalse);
    await tokens.remove('aaaa1', revoke: true, dropPushToken: drop);
    expect(calls, isEmpty);
    expect(dropped, isEmpty);
  });

  test('removal waits for a registration still on its way, then deletes (never the other way round)', () async {
    keyedDevice('aaaa1');
    final gate = Completer<void>();
    answer = (method, _) async {
      if (method == 'PUT') await gate.future;
      return (status: 200, body: '{}');
    };
    final reg = tokens.register('aaaa1');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    state.removeDevice('aaaa1');
    final rem = tokens.remove('aaaa1', revoke: true, dropPushToken: drop);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(calls, ['PUT /m/${state.machineId}/devices/aaaa1/token-hash']);
    gate.complete();
    await reg;
    await rem;
    expect(calls.last, 'DELETE /m/${state.machineId}/devices/aaaa1/token-hash?revoke=1');
    expect(dropped, isEmpty);
    expect(tokens.registered('aaaa1'), isFalse);
  });

  test('release (allowed again) drops the old registration; the new key is registered after', () async {
    keyedDevice('aaaa1');
    await tokens.register('aaaa1');
    await tokens.release('aaaa1');
    expect(calls.last, 'DELETE /m/${state.machineId}/devices/aaaa1/token-hash?release=1');
    expect(tokens.registered('aaaa1'), isFalse);
    answer = (_, _) async => (status: 404, body: '{"error":"notFound"}');
    await tokens.release('aaaa1'); // an older relay: nothing to do, nothing else sent
    expect(dropped, isEmpty);
  });

  test('removal at an older relay (404) or a failed DELETE drops the push token the old way', () async {
    answer = (_, _) async => (status: 404, body: '{"error":"notFound"}');
    await tokens.remove('dddd4', revoke: false, dropPushToken: drop);
    expect(calls, ['DELETE /m/${state.machineId}/devices/dddd4/token-hash']);
    expect(dropped.single.path, '/m/${state.machineId}/devices/dddd4/push-token');
    answer = (_, _) async => throw const SocketException('no network');
    await tokens.remove('eeee5', revoke: true, dropPushToken: drop);
    expect(dropped, hasLength(2));
  });
}
