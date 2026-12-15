// The result of a multi-hop traceroute (client protocol 1.10, docs/TRACEROUTE.md):
// the path a probe took out to a node and the path its answer took back, each
// hop with the signal the receiving radio measured (RSSI, and from protocol
// 1.20 the SNR). Plain data, no Flutter, so other screens (history, the map)
// can use it.

import '../link/geo.dart' show LatLon;

/// One radio on a traced path.
class TraceStep {
  /// Creates a step.
  const TraceStep({required this.node, required this.rssiDbm, this.snrQdb});

  /// The node ID of the radio that received the frame.
  final int node;

  /// How strongly that radio heard the frame it received, in dBm. On the way
  /// out that is the probe from the hop before it; on the way back, the answer.
  final int rssiDbm;

  /// That radio's SNR for the frame, in quarter-dB (protocol 1.20); null when
  /// it reported none (older firmware, or a radio without the reading).
  final int? snrQdb;

  /// [snrQdb] in dB.
  double? get snrDb => snrQdb == null ? null : snrQdb! / 4;

  /// The JSON form, for saving.
  Map<String, Object> toJson() => {'node': node, 'rssi': rssiDbm, 'snr': ?snrQdb};

  /// Reads [toJson]'s form; null when malformed.
  static TraceStep? fromJson(Object? j) {
    if (j is! Map) return null;
    final node = j['node'], rssi = j['rssi'], snr = j['snr'];
    if (node is! int || rssi is! int || (snr != null && snr is! int)) return null;
    return TraceStep(node: node, rssiDbm: rssi, snrQdb: snr as int?);
  }

  @override
  bool operator ==(Object other) =>
      other is TraceStep && other.node == node && other.rssiDbm == rssiDbm && other.snrQdb == snrQdb;

  @override
  int get hashCode => Object.hash(node, rssiDbm, snrQdb);
}

/// A finished traceroute.
class PathTrace {
  /// Creates a trace result.
  const PathTrace({
    required this.target,
    required this.answered,
    required this.at,
    this.out = const [],
    this.back = const [],
  });

  /// An unanswered trace: nothing is known about the path.
  const PathTrace.unanswered({required this.target, required this.at})
    : answered = false,
      out = const [],
      back = const [];

  /// The node traced to.
  final int target;

  /// Whether its answer came back in time. When false, [out] and [back] are
  /// empty: a lost probe or answer tells nothing about where it was lost.
  final bool answered;

  /// When the result arrived.
  final DateTime at;

  /// The way out: the relays in order, then [target].
  final List<TraceStep> out;

  /// The way back: the relays from [target] in order, then our own radio.
  final List<TraceStep> back;

  /// Hops on the way out (the number of radio transmissions).
  int get hopsOut => out.length;

  /// Hops on the way back.
  int get hopsBack => back.length;

  /// The relays on the way out, without the target.
  List<int> get relaysOut => [for (final s in out.take(out.isEmpty ? 0 : out.length - 1)) s.node];

  /// The relays on the way back, without our own radio.
  List<int> get relaysBack => [for (final s in back.take(back.isEmpty ? 0 : back.length - 1)) s.node];

  /// Whether the answer came back through the same relays the probe took
  /// (in reverse). Routes here are not fixed, so this is often false.
  bool get sameWayBack => answered && _listEq(relaysOut.reversed.toList(), relaysBack);

  /// The weakest reading on either way, or null when unanswered.
  TraceStep? get weakest {
    TraceStep? w;
    for (final s in [...out, ...back]) {
      if (w == null || s.rssiDbm < w.rssiDbm) w = s;
    }
    return w;
  }

  /// The JSON form, for saving.
  Map<String, Object> toJson() => {
    'target': target,
    'answered': answered,
    'at': at.toUtc().toIso8601String(),
    'out': [for (final s in out) s.toJson()],
    'back': [for (final s in back) s.toJson()],
  };

  /// Reads [toJson]'s form; null when malformed.
  static PathTrace? fromJson(Object? j) {
    if (j is! Map) return null;
    final target = j['target'], answered = j['answered'], at = DateTime.tryParse('${j['at']}');
    if (target is! int || answered is! bool || at == null) return null;
    List<TraceStep>? steps(Object? v) {
      if (v is! List) return null;
      final r = <TraceStep>[];
      for (final e in v) {
        final s = TraceStep.fromJson(e);
        if (s == null) return null;
        r.add(s);
      }
      return r;
    }

    final out = steps(j['out']), back = steps(j['back']);
    if (out == null || back == null) return null;
    if (!answered) return PathTrace.unanswered(target: target, at: at.toLocal());
    return PathTrace(target: target, answered: true, at: at.toLocal(), out: out, back: back);
  }
}

/// The most traces kept per radio, newest last.
const kTraceHistoryMax = 50;

/// [history] with [t] added at the end, oldest dropped past [max].
List<PathTrace> recordTrace(List<PathTrace> history, PathTrace t, {int max = kTraceHistoryMax}) {
  final all = [...history, t];
  return all.length <= max ? all : all.sublist(all.length - max);
}

/// Reads a saved history; malformed entries are skipped.
List<PathTrace> traceHistoryFromJson(Object? j) => [
  if (j is List)
    for (final e in j) ?PathTrace.fromJson(e),
];

/// One radio transmission on a traced path, as the map draws it.
class TraceLeg {
  /// Creates a leg.
  const TraceLeg({required this.from, required this.step, required this.back, this.a, this.b});

  /// The node that transmitted.
  final int from;

  /// The node that received, and its reading.
  final TraceStep step;

  /// Whether this is on the way back.
  final bool back;

  /// Where [from] and the receiver are, when known; a leg missing either is
  /// listed but not drawn.
  final LatLon? a, b;

  /// Whether both ends have a position.
  bool get drawable => a != null && b != null;
}

/// The legs of [t] both ways, starting from [me] on the way out and from the
/// target on the way back, with positions from [posOf] (null: unknown).
List<TraceLeg> traceLegs(PathTrace t, int me, LatLon? Function(int) posOf) {
  final legs = <TraceLeg>[];
  void way(List<TraceStep> steps, int start, bool back) {
    var from = start;
    for (final s in steps) {
      legs.add(TraceLeg(from: from, step: s, back: back, a: posOf(from), b: posOf(s.node)));
      from = s.node;
    }
  }

  if (!t.answered) return legs;
  way(t.out, me, false);
  way(t.back, t.target, true);
  return legs;
}

bool _listEq(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
