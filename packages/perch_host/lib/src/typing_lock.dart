// One operation at a time per terminal session. Anything that reads a session's screen and
// then presses keys or types into it (a phone message, a card answer, Stop, a rename,
// Model…, the limit tracker's "please continue", the task board's notes) runs inside
// [TypingLocks.run] for that session's process id: two of them at once would interleave
// their keys into one garbled message, or answer a dialog with a message's Enter.
import 'dart:async';

/// A lock held by the operation running in this zone.
class _Hold {
  final int pid;
  bool active = true;
  _Hold(this.pid);
}

/// Async locks keyed by process id, re-entrant within one operation: an operation that
/// already holds a pid's lock (and calls something that takes it again) goes straight on.
/// A timer or unawaited task started inside an operation and still running after it ended
/// waits like anyone else.
class TypingLocks {
  /// This instance's zone key: a hold on another instance (another kind of lock with the
  /// same number) is not this one's.
  final Object _holdsKey = Object();
  final Map<int, Future<void>> _tails = {};
  final Map<int, int> _queued = {};

  /// Whether an operation on [pid] runs or waits now.
  bool isBusy(int pid) => (_queued[pid] ?? 0) > 0;

  /// Runs [body] once every earlier operation on [pid] has finished.
  Future<T> run<T>(int pid, Future<T> Function() body) {
    final holds = (Zone.current[_holdsKey] as List<_Hold>?) ?? const <_Hold>[];
    if (holds.any((h) => h.pid == pid && h.active)) return body();
    final before = _tails[pid] ?? Future<void>.value();
    final done = Completer<void>();
    final tail = done.future;
    _tails[pid] = tail;
    _queued[pid] = (_queued[pid] ?? 0) + 1;
    final hold = _Hold(pid);
    return before.then((_) => runZoned(body, zoneValues: {_holdsKey: [...holds, hold]})).whenComplete(() {
      hold.active = false;
      final left = (_queued[pid] ?? 1) - 1;
      if (left <= 0) {
        _queued.remove(pid);
      } else {
        _queued[pid] = left;
      }
      if (identical(_tails[pid], tail)) _tails.remove(pid);
      done.complete();
    });
  }
}
