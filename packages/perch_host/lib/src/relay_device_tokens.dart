// Per-device relay tokens. A newer app reaches the relay with a token of its own, derived
// from its device key ([relayOwnDeviceToken]), once it has that key; the host registers the
// token's hash with the relay (`PUT /m/<machine>/devices/<device>/token-hash`, host token),
// and from then on the relay takes only that token for the device id. Removing the device
// deletes the hash (`DELETE`, which also drops its push token at the relay and, for such
// devices, revokes the id so the shared token does not open it again).
//
// Without this every device reached the relay with one token derived from the pairing
// secret, and a removed device (which still knows the secret: rotating it would lock out
// every phone) could drop another device's push token or keep replacing its relay socket.
//
// Compatibility: older apps never say they use their own token, so nothing is registered for
// them and they keep the shared token. An older relay answers 404: the host remembers that
// until it connects to the relay again, and removal falls back to dropping the push token
// with the shared token, as before.
import 'dart:async';
import 'dart:convert';

import 'package:perch_protocol/perch_protocol.dart';

import 'approval_dialog.dart' show shortDeviceId;
import 'host_board_relay.dart' show ioRelayHttp;
import 'host_state.dart';

class RelayDeviceTokens {
  final HostState state;
  final RelayHttp http;

  /// One line per failure worth knowing (no token or hash in it).
  final void Function(String line)? log;

  RelayDeviceTokens({required this.state, RelayHttp? http, this.log}) : http = http ?? ioRelayHttp;

  /// What the relay holds for each device id in this run: `<relay>|<machine>|<hash>`.
  final Map<String, String> _registered = {};

  /// `<relay>|<machine>` of relays that answered 404 (no such endpoint: an older relay).
  final Set<String> _unsupported = {};

  /// One request at a time per device, in order: a removal never overtakes a registration
  /// still on its way (which would leave the removed device's hash at the relay).
  final Map<String, Future<void>> _queue = {};

  String? get _scope {
    final url = state.relayUrl;
    return url == null ? null : '$url|${state.machineId}';
  }

  Map<String, String> get _hostHeaders => {'Authorization': 'Bearer ${state.hostToken}'};

  Future<T> _serial<T>(String deviceId, Future<T> Function() op) {
    final done = Completer<T>();
    final prev = _queue[deviceId] ?? Future<void>.value();
    final next = prev.then((_) async {
      try {
        done.complete(await op());
      } catch (e, st) {
        done.completeError(e, st);
      }
    });
    _queue[deviceId] = next;
    unawaited(next.whenComplete(() {
      if (identical(_queue[deviceId], next)) _queue.remove(deviceId);
    }));
    return done.future;
  }

  /// Whether the relay holds [deviceId]'s current hash (registered in this run).
  bool registered(String deviceId) {
    final d = state.device(deviceId);
    final key = d?.keyBytes;
    final scope = _scope;
    if (d == null || key == null || scope == null) return false;
    return _registered[deviceId] == '$scope|${tokenHash(relayOwnDeviceToken(key))}';
  }

  /// Registers [deviceId]'s own token with the relay, when its app uses one and it has used
  /// its key (before that it picks the key up over the pairing secret, with the shared
  /// token). Does nothing when the relay already has it in this run. True: the relay has it.
  Future<bool> register(String deviceId) => _serial(deviceId, () => _register(deviceId));

  Future<bool> _register(String deviceId) async {
    final d = state.device(deviceId);
    final key = d?.keyBytes;
    final url = state.relayUrl;
    final scope = _scope;
    if (d == null || !d.relayToken || !d.keyed || key == null || url == null || scope == null) return false;
    if (_unsupported.contains(scope)) return false;
    final hash = tokenHash(relayOwnDeviceToken(key));
    final want = '$scope|$hash';
    if (_registered[deviceId] == want) return true;
    final ({int status, String body}) r;
    try {
      r = await http('PUT', relayHttpUri(url, state.machineId, 'devices/$deviceId/token-hash'),
          {..._hostHeaders, 'Content-Type': 'application/json'}, jsonEncode({'hash': hash}));
    } catch (e) {
      log?.call('Relay: could not register the token of device ${shortDeviceId(deviceId)} ($e); trying again later.');
      return false;
    }
    if (r.status == 404) {
      // An older relay: devices keep the shared token there.
      _unsupported.add(scope);
      return false;
    }
    if (r.status != 200) {
      log?.call('Relay: registering the token of device ${shortDeviceId(deviceId)} answered ${r.status}.');
      return false;
    }
    _registered[deviceId] = want;
    return true;
  }

  /// After the host connected to the relay (start, a new relay, a reconnect): registers every
  /// device that uses its own token. Asks again a relay that answered 404 before (it may have
  /// been updated meanwhile).
  Future<void> registerAll() async {
    final scope = _scope;
    if (scope != null) _unsupported.remove(scope);
    for (final d in List.of(state.devices)) {
      if (d.relayToken && d.keyed) await register(d.id);
    }
  }

  /// The device was allowed (again: a new key): the relay drops any hash of its old key and
  /// any revoke, so the shared token opens its id until it has used the new key (it may pick
  /// the key up over the relay). An older relay (404) has nothing to drop.
  Future<void> release(String deviceId) => _serial(deviceId, () async {
        _registered.remove(deviceId);
        final url = state.relayUrl;
        if (url == null) return;
        final uri = relayHttpUri(url, state.machineId, 'devices/$deviceId/token-hash')
            .replace(queryParameters: {'release': '1'});
        try {
          await http('DELETE', uri, _hostHeaders, null);
        } catch (_) {}
      });

  /// The device was removed: the relay drops its hash and push token and closes its sockets.
  /// [revoke] (its app used its own token): the relay keeps the shared token out of the id
  /// too. An older relay (404) only gets the push token dropped, with the shared token.
  Future<void> remove(String deviceId, {required bool revoke, required PushDrop dropPushToken}) =>
      _serial(deviceId, () async {
        _registered.remove(deviceId);
        final url = state.relayUrl;
        if (url == null) return;
        var uri = relayHttpUri(url, state.machineId, 'devices/$deviceId/token-hash');
        if (revoke) uri = uri.replace(queryParameters: {'revoke': '1'});
        int? status;
        try {
          status = (await http('DELETE', uri, _hostHeaders, null)).status;
        } catch (_) {}
        if (status == 200) return;
        try {
          await dropPushToken(relayHttpUri(url, state.machineId, 'devices/$deviceId/push-token'));
        } catch (_) {}
      });
}

/// Drops a device's push token at the relay the old way (POST `{"token":null}` with the
/// shared device token) at [uri].
typedef PushDrop = Future<void> Function(Uri uri);
