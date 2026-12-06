// What a push message turns into on the device: it is opened with the pairing secret of
// the machine it names, then shown (one notification per session, replaced by the next)
// or withdrawn. A message that does not open is dropped without a trace.
import 'dart:convert';

import 'dart:async';

import 'package:perch_protocol/perch_protocol.dart';

import '../connection/host_connection.dart';
import '../connection/machine_store.dart';
import '../state/session_prefs.dart';

/// The Android notification channel for everything Perch shows.
const perchChannelId = 'perch_needs_you';
const perchChannelName = 'Sessions that need you';
const perchChannelDescription = 'A Claude Code session asks something, is blocked, or finished a turn.';

/// The one notification id for a session of a machine (FNV-1a, 31 bits).
int notificationIdFor(String machineId, String sessionId) {
  var h = 0x811c9dc5;
  for (final b in utf8.encode('$machineId/$sessionId')) {
    h ^= b;
    h = (h * 0x01000193) & 0xffffffff;
  }
  return h & 0x7fffffff;
}

/// Whether a notification in the tray (by its [payload]) is about [machineId]: those go
/// when the machine is removed from the phone.
bool notificationIsFor(String? payload, String machineId) => PushTap.decode(payload)?.machineId == machineId;

/// The buttons on a notification.
abstract final class PushActions {
  /// "Usage is back": send please continue to every session still paused.
  static const continueNow = 'continue';

  /// "Resumed without the subagent": interrupt the session.
  static const stop = 'stop';

  /// Open the app there.
  static const open = 'open';
}

/// A notification's button: its id (one of [PushActions]), its label, and whether it opens
/// the app (the others act in the background).
typedef PushButton = ({String id, String label, bool opensApp});

/// The buttons a notification of [kind] has.
List<PushButton> pushButtonsFor(String kind) => switch (kind) {
      PushKinds.usageBack => const [
          (id: PushActions.continueNow, label: 'Continue', opensApp: false),
          (id: PushActions.open, label: 'Open', opensApp: true),
        ],
      PushKinds.resumedChanged => const [
          (id: PushActions.stop, label: 'Stop', opensApp: false),
          (id: PushActions.open, label: 'Open', opensApp: true),
        ],
      _ => const [],
    };

/// What a tapped notification (or one of its buttons) opens or does.
class PushTap {
  final String machineId;
  final String sessionId;
  final String? promptId;

  /// What to do as well ([PushActions.continueNow], [PushActions.stop]); null: just open.
  final String? action;

  /// When [action]'s button was pressed (ms since the epoch; null: a notification from an
  /// older app, which said nothing).
  final int? atMs;
  const PushTap({required this.machineId, required this.sessionId, this.promptId, this.action, this.atMs});

  /// A notification about the machine, not a session (its usage limit, the relay pool,
  /// Claude Code changed): opens the machine.
  bool get forMachine => sessionId == usageLimitPushId || sessionId == relayPoolPushId || sessionId == driftPushId;

  PushTap withAction(String? a, {int? atMs}) =>
      PushTap(machineId: machineId, sessionId: sessionId, promptId: promptId, action: a, atMs: atMs);

  String encode() => jsonEncode({
        'm': machineId,
        's': sessionId,
        if (promptId != null) 'p': promptId,
        if (action != null) 'a': action,
        if (atMs != null) 'at': atMs,
      });

  static PushTap? decode(String? payload) {
    if (payload == null || payload.isEmpty) return null;
    try {
      final j = jsonDecode(payload);
      if (j is! Map || j['m'] is! String || j['s'] is! String) return null;
      return PushTap(
          machineId: j['m'] as String,
          sessionId: j['s'] as String,
          promptId: j['p'] as String?,
          action: j['a'] is String ? j['a'] as String : null,
          atMs: j['at'] is int ? j['at'] as int : null);
    } catch (_) {
      return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is PushTap &&
      other.machineId == machineId &&
      other.sessionId == sessionId &&
      other.promptId == promptId &&
      other.action == action &&
      other.atMs == atMs;

  @override
  int get hashCode => Object.hash(machineId, sessionId, promptId, action, atMs);
}

/// The message a notification button sends to the host (null: it only opens the app).
ClientMessage? pushActionMessage(PushTap t) => switch (t.action) {
      PushActions.continueNow =>
        UsageLimitChoice(choice: LimitChoices.continueNow, sessionId: t.forMachine ? null : t.sessionId),
      PushActions.stop => Interrupt(sessionId: t.sessionId),
      _ => null,
    };

/// How old a pressed button may be when the app sends it after all: a Stop or Continue
/// hours later is no longer what the owner meant.
const pushActionMaxAge = Duration(minutes: 5);

/// What became of a tapped notification's button ([sendTappedAction]).
enum TappedAction {
  /// No button: the tap only opens.
  none,

  /// The machine has it.
  sent,

  /// Pressed more than [pushActionMaxAge] ago: not sent.
  expired,

  /// The machine could not be reached in time: not sent.
  failed,
}

/// Sends the button of a tapped notification (the one the background could not send) once
/// [c] is online, unless it was pressed more than [maxAge] ago. A tap from an older app's
/// notification (no time) is sent as before.
Future<TappedAction> sendTappedAction(HostConnection c, PushTap tap,
    {DateTime? now,
    Duration maxAge = pushActionMaxAge,
    Duration within = const Duration(seconds: 20)}) async {
  final message = pushActionMessage(tap);
  if (message == null) return TappedAction.none;
  final at = tap.atMs;
  if (at != null && (now ?? DateTime.now()).millisecondsSinceEpoch - at > maxAge.inMilliseconds) {
    return TappedAction.expired;
  }
  return await c.sendWhenOnline(message, within: within) ? TappedAction.sent : TappedAction.failed;
}

/// What the app tells the owner about [r] (null: nothing to say).
String? tappedActionNote(TappedAction r, PushTap tap) {
  final stop = tap.action == PushActions.stop;
  return switch (r) {
    TappedAction.expired => stop
        ? 'Stop was not sent: it was pressed too long ago. Stop the session here if it still runs.'
        : 'Continue was not sent: it was pressed too long ago. Continue here if the work is still paused.',
    TappedAction.failed => stop
        ? "Couldn't reach the machine to stop the session. Stop it here once it is online."
        : "Couldn't reach the machine to continue. Continue here once it is online.",
    _ => null,
  };
}

/// Where notifications go (the platform's notification tray; a fake in tests).
abstract interface class NotificationSink {
  Future<void> show(
      {required int id,
      required String title,
      required String body,
      required String payload,
      List<PushButton> buttons = const []});
  Future<void> cancel(int id);
}

/// Handles one push message's data (`m`: machine id, `p`: sealed payload). Returns the
/// note it showed or withdrew, or null when the message was dropped. A session [muted] on
/// this phone shows nothing (withdrawals still go through); a machine's usage-limit
/// notification shows unless every session it names is muted. [foreground]: the app is in
/// front, where a resumed-differently toast says it already.
Future<PushNote?> handlePushData(Map<String, dynamic> data, List<Machine> machines, NotificationSink sink,
    {bool Function(String machineId, String sessionId)? muted, bool foreground = false}) async {
  final mid = data['m'];
  final sealed = data['p'];
  if (mid is! String || sealed is! String) return null;
  Machine? machine;
  for (final m in machines) {
    if (m.id == mid && m.secretBytes != null) machine = m;
  }
  if (machine == null) return null;
  // This device's own key first (a host with device keys), then the pairing secret.
  final key = machine.keyBytes;
  final note = (key == null ? null : openPush(key, mid, sealed)) ?? openPush(machine.secretBytes!, mid, sealed);
  if (note == null) return null;
  final id = notificationIdFor(mid, note.sessionId);
  // Only what the host sealed counts: the relay's own flag is not trusted.
  if (note.isWithdraw) {
    await sink.cancel(id);
    return note;
  }
  if (note.kind == PushKinds.resumedChanged && foreground) return null;
  // A session muted under any id it had (it may have moved to a new one).
  if (muted != null && note.isMuted((s) => muted(mid, s))) return null;
  await sink.show(
    id: id,
    // This device's alias for the machine wins over the name the host sealed in.
    title: machine.alias ?? (note.title.isEmpty ? machine.label : note.title),
    body: note.body,
    payload: PushTap(machineId: mid, sessionId: note.sessionId, promptId: note.promptId).encode(),
    buttons: pushButtonsFor(note.kind),
  );
  return note;
}

/// [handlePushData] with the machines and muted sessions as saved now (aliases included),
/// also in the background isolate.
Future<PushNote?> showPushFromStore(Map<String, dynamic> data, NotificationSink sink, {bool foreground = false}) async {
  final prefs = SessionPrefs();
  await prefs.load(fresh: true);
  return handlePushData(data, await MachineStore().load(fresh: true), sink, muted: prefs.isMuted, foreground: foreground);
}

/// Sends what a notification button asks for ([PushTap.action]) to its machine through a
/// connection of its own (the app may not be running): the relay or the LAN, whichever
/// answers within [within]. True when the host got it.
Future<bool> sendPushAction(PushTap tap, List<Machine> machines, String deviceId,
    {ChannelFactory? channelFactory, Duration within = const Duration(seconds: 20)}) async {
  final message = pushActionMessage(tap);
  Machine? machine;
  for (final m in machines) {
    if (m.id == tap.machineId) machine = m;
  }
  if (message == null || machine == null || machine.needsPairing) return false;
  final c = HostConnection(machine,
      channelFactory: channelFactory, deviceName: 'Perch notification', deviceId: deviceId, lanTimeout: const Duration(seconds: 2));
  try {
    if (message is UsageLimitChoice) {
      // The host answers with the limit: proof it was received.
      if (!await c.sendWhenOnline(const ListSessions(), within: within)) return false;
      try {
        await c.chooseLimit(message.choice, sessionId: message.sessionId);
        return true;
      } on SessionActionFailed {
        return false;
      }
    }
    if (!await c.sendWhenOnline(message, within: within)) return false;
    // No answer comes for an interrupt: give the frame a moment to leave.
    await Future<void>.delayed(const Duration(milliseconds: 800));
    return true;
  } finally {
    c.dispose();
  }
}
