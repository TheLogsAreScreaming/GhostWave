/// How the mesh looks from this phone: nodes heard, how many messages got
/// through, and how strong the nodes heard directly are. Worked out only from
/// what the app already keeps; nothing is sent to measure it.
library;

import 'models.dart';
import 'node_journal.dart';

/// The overall reading.
enum HealthVerdict {
  /// Not enough to go on yet.
  unknown,

  /// Messages get through and nodes are heard.
  good,

  /// Some trouble: missed messages or weak signals.
  fair,

  /// Most messages fail, or nothing is heard.
  poor,
}

/// A node heard directly, with the signal of its last beacon.
typedef DirectNode = ({int nodeId, int rssiDbm});

/// Signal below this (dBm) counts as weak.
const int kWeakSignalDbm = -110;

/// A direct neighbour counts as present when heard this recently.
const Duration kNeighborFresh = Duration(minutes: 30);

/// The numbers behind the screen, worked out at [at].
class MeshHealth {
  /// Works it out from the app's data.
  factory MeshHealth.of({
    required DateTime now,
    required Map<int, List<ChatMessage>> messages,
    required Map<String, List<ChannelMessage>> channelMessages,
    required NodeJournal journal,
    required Map<int, Neighbor> neighbors,
  }) {
    final hourAgo = now.subtract(const Duration(hours: 1));
    final dayAgo = now.subtract(const Duration(hours: 24));
    final weekAgo = now.subtract(const Duration(days: 7));

    var heardHour = 0, heardDay = 0;
    for (final e in journal.entries.values) {
      if (e.lastHeard.isAfter(hourAgo)) heardHour++;
      if (e.lastHeard.isAfter(dayAgo)) heardDay++;
    }

    ({int delivered, int failed}) outcome(DateTime since) {
      var d = 0, f = 0;
      for (final thread in messages.values) {
        for (final m in thread) {
          if (!m.outgoing || m.at.isBefore(since)) continue;
          if (m.state == MsgState.delivered) d++;
          if (m.state == MsgState.failed) f++;
        }
      }
      return (delivered: d, failed: f);
    }

    var channelDay = 0;
    for (final thread in channelMessages.values) {
      channelDay += thread.where((m) => m.at.isAfter(dayAgo)).length;
    }

    final direct = <DirectNode>[
      for (final n in neighbors.values)
        if (n.rssiDbm case final rssi? when now.difference(n.lastSeen) <= kNeighborFresh)
          (nodeId: n.nodeId, rssiDbm: rssi),
    ]..sort((a, b) => b.rssiDbm.compareTo(a.rssiDbm));
    final directCount = neighbors.values.where((n) => now.difference(n.lastSeen) <= kNeighborFresh).length;

    return MeshHealth._(
      at: now,
      heardLastHour: heardHour,
      heardLastDay: heardDay,
      known: journal.entries.length,
      directNow: directCount,
      direct: direct,
      day: outcome(dayAgo),
      week: outcome(weekAgo),
      channelMessagesDay: channelDay,
    );
  }

  const MeshHealth._({
    required this.at,
    required this.heardLastHour,
    required this.heardLastDay,
    required this.known,
    required this.directNow,
    required this.direct,
    required this.day,
    required this.week,
    required this.channelMessagesDay,
  });

  /// When this was worked out.
  final DateTime at;

  /// Nodes heard in the last hour.
  final int heardLastHour;

  /// Nodes heard in the last 24 hours.
  final int heardLastDay;

  /// Nodes ever logged in the journal.
  final int known;

  /// Nodes whose beacons reached this radio directly in the last 30 minutes.
  final int directNow;

  /// Of those, the ones that reported a signal, strongest first.
  final List<DirectNode> direct;

  /// Direct messages sent in the last 24 hours that were delivered or failed
  /// (ones still on their way are not counted).
  final ({int delivered, int failed}) day;

  /// The same over 7 days.
  final ({int delivered, int failed}) week;

  /// Channel messages sent or received in the last 24 hours.
  final int channelMessagesDay;

  /// Share of finished direct messages delivered, 0..1; null with none.
  static double? rate(({int delivered, int failed}) o) {
    final n = o.delivered + o.failed;
    return n == 0 ? null : o.delivered / n;
  }

  /// The middle signal of the nodes heard directly; null with none.
  int? get medianRssi {
    if (direct.isEmpty) return null;
    final sorted = [for (final d in direct) d.rssiDbm]..sort();
    return sorted[sorted.length ~/ 2];
  }

  /// Direct nodes below [kWeakSignalDbm].
  int get weakCount => direct.where((d) => d.rssiDbm < kWeakSignalDbm).length;

  /// The overall reading and the one reason that decided it.
  (HealthVerdict, String) get verdict {
    final dayRate = rate(day);
    final finished = day.delivered + day.failed;
    if (known == 0 && finished == 0) {
      return (HealthVerdict.unknown, 'Nothing heard or sent yet. Stay connected for a while.');
    }
    if (finished >= 4 && dayRate! < 0.5) {
      return (HealthVerdict.poor, 'Most direct messages in the last 24 hours were not delivered.');
    }
    if (heardLastHour == 0 && directNow == 0) {
      return (HealthVerdict.poor, 'No node has been heard in the last hour.');
    }
    if (finished >= 4 && dayRate! < 0.8) {
      return (HealthVerdict.fair, 'Some direct messages in the last 24 hours were not delivered.');
    }
    if (direct.isNotEmpty && weakCount * 2 > direct.length) {
      return (HealthVerdict.fair, 'Most nodes heard directly are weak (below $kWeakSignalDbm dBm).');
    }
    if (finished == 0) {
      return (HealthVerdict.good, 'Nodes are being heard. No direct messages to judge delivery by yet.');
    }
    return (HealthVerdict.good, 'Messages get through and nodes are being heard.');
  }
}
