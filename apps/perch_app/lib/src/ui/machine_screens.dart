// Screens that show one machine's connection (its sessions, one session). When the machine
// is removed from the phone, or paired again and given a new connection, they close: they
// would otherwise keep showing (and sending through) a connection that is gone.
import 'package:flutter/widgets.dart';

import '../connection/host_connection.dart';

abstract final class MachineScreens {
  static final Map<Route<dynamic>, HostConnection> _open = {};

  /// The route of [context] shows [connection]; returns that route (for [unbind]). Called
  /// from didChangeDependencies.
  static Route<dynamic>? bind(BuildContext context, HostConnection connection) {
    final route = ModalRoute.of(context);
    if (route != null) _open[route] = connection;
    return route;
  }

  /// [route]'s screen is going.
  static void unbind(Route<dynamic>? route) {
    if (route != null) _open.remove(route);
  }

  /// Closes every screen whose connection [stale] says is no longer the machine's.
  static void closeStale(bool Function(HostConnection connection) stale) {
    for (final e in [..._open.entries]) {
      final route = e.key;
      if (!stale(e.value)) continue;
      _open.remove(route);
      if (route.isActive) route.navigator?.removeRoute(route);
    }
  }
}
