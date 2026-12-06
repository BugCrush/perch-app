// Hybrid logical clock: the version of every board record group
// (docs/superpowers/specs/2026-11-24-projects-first-board-design.md, 4.2). A version is
// (milliseconds, counter, writer); every writer keeps its clock moving forward past
// anything it has seen, so "newer" stays newer between devices whose clocks disagree.
//
// Encoded as `<ms, 15 digits>-<counter, 6 digits>-<writer>`, so comparing the strings
// orders them like the clocks (the relay compares the strings, never reads anything else).

import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;

final _encoded = RegExp(r'^(\d{15})-(\d{6})-([^-]+)$');

String _cleanWriter(String w) => w.replaceAll('-', '_');

class Hlc implements Comparable<Hlc> {
  final int ms;
  final int counter;
  final String writer;

  Hlc(this.ms, this.counter, String writer) : writer = _cleanWriter(writer);
  const Hlc._(this.ms, this.counter, this.writer);

  /// Older than every real version.
  static const zero = Hlc._(0, 0, '0');

  /// The largest counter the encoding holds (six digits); the clock moves to the next
  /// millisecond instead of passing it.
  static const maxCounter = 999999;

  /// The smallest version after this one, written by [writer].
  Hlc next(String writer) => counter < maxCounter ? Hlc(ms, counter + 1, writer) : Hlc(ms + 1, 0, writer);

  String encode() => '${ms.toString().padLeft(15, '0')}-${counter.toString().padLeft(6, '0')}-$writer';

  static Hlc? parse(String s) {
    final m = _encoded.firstMatch(s);
    if (m == null) return null;
    return Hlc._(int.parse(m.group(1)!), int.parse(m.group(2)!), m.group(3)!);
  }

  @override
  int compareTo(Hlc other) {
    if (ms != other.ms) return ms.compareTo(other.ms);
    if (counter != other.counter) return counter.compareTo(other.counter);
    return writer.compareTo(other.writer);
  }

  bool operator >(Hlc other) => compareTo(other) > 0;
  bool operator <(Hlc other) => compareTo(other) < 0;

  @override
  bool operator ==(Object other) => other is Hlc && other.ms == ms && other.counter == counter && other.writer == writer;
  @override
  int get hashCode => Object.hash(ms, counter, writer);
  @override
  String toString() => encode();
}

/// One writer's clock.
class HlcClock {
  /// A version seen further than this ahead of the wall clock comes from a broken clock:
  /// following it would pin this clock to its millisecond (only the counter moving).
  static const maxAhead = Duration(days: 1);

  final String writer;
  final DateTime Function() _now;
  Hlc _last;

  HlcClock(String writer, {DateTime Function()? now})
      : writer = _cleanWriter(writer),
        _now = now ?? DateTime.now,
        _last = Hlc.zero;

  Hlc get last => _last;

  /// A version newer than anything this clock has made or seen.
  Hlc tick() {
    final wall = _now().millisecondsSinceEpoch;
    if (wall > _last.ms) return _last = Hlc(wall, 0, writer);
    return _last = _last.next(writer);
  }

  /// Takes note of a version seen elsewhere: the next tick goes past it.
  /// One from further than [maxAhead] in the future is ignored.
  void observe(Hlc seen) {
    if (seen.ms - _now().millisecondsSinceEpoch > maxAhead.inMilliseconds) return;
    if (seen > _last) _last = Hlc._(seen.ms, seen.counter, seen.writer);
  }
}

/// The version of a group taken from an older app's whole list (projects, the model table),
/// which carries only the list's time. Two older apps may send different values with the
/// same time: the writer names the content (a hash), so every device orders them the same
/// way and the same value always gets the same version.
Hlc legacyVersion(int ms, Object? value) =>
    Hlc(ms, 0, 'legacy_${crypto.sha256.convert(utf8.encode(jsonEncode(value))).toString().substring(0, 16)}');
