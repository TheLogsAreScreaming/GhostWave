/// Puts the parts of split messages back together for display. The parts stay
/// separate [ChatMessage]s underneath, each with its own delivery state, retry
/// and receipt; only the chat view joins them.
library;

import 'message_split.dart';
import 'models.dart';

/// Parts of one message further apart than this are not joined: the tag is
/// one byte, so after a while it can come round again.
const Duration kPartWindow = Duration(hours: 1);

/// An unfinished long message whose newest part is older than this stops
/// waiting: its gaps read "missing" instead of "not received yet". Parts are
/// sent back to back, so one that has not come after this long was lost (a
/// late one still joins, within [kPartWindow]).
const Duration kPartTimeout = Duration(minutes: 10);

/// The text of a long message from its parts by index, with a marker for each
/// gap.
String joinParts(int total, String? Function(int index) body, {required bool expired}) => [
  for (var i = 1; i <= total; i++)
    body(i) ?? (expired ? '[part $i of $total missing]' : '[part $i of $total not received yet]'),
].join(' ');

/// Groups tagged parts of [thread] (oldest first). [keyOf] tells senders apart
/// (direction for a DM, sender for a channel). Returns each row as a single
/// message or as the parts of one long message by index, in the order the
/// first part of each appeared. See [groupThread] for the rules.
List<(T?, int, Map<int, T>)> _groupParts<T>(
  List<T> thread, {
  required String Function(T) textOf,
  required DateTime Function(T) atOf,
  required String Function(T) senderOf,
}) {
  final rows = <(T?, int, Map<int, T>)>[];
  final open = <String, (int, Map<int, T>)>{};
  DateTime first(Map<int, T> parts) => parts.values.map(atOf).reduce((a, b) => a.isBefore(b) ? a : b);
  for (final m in thread) {
    final p = parsePart(textOf(m));
    if (p == null) {
      rows.add((m, 1, <int, T>{}));
      continue;
    }
    final key = '${senderOf(m)}:${p.group}:${p.total}';
    var g = open[key];
    if (g != null && atOf(m).difference(first(g.$2)).abs() > kPartWindow) g = null;
    final same = g?.$2[p.index];
    if (same != null) {
      if (textOf(same) == textOf(m)) continue; // the same part again (a retry or a replay)
      g = null; // the tag came round: a different message
    }
    if (g == null) {
      g = (p.total, <int, T>{});
      open[key] = g;
      rows.add((null, p.total, g.$2));
    }
    g.$2.putIfAbsent(p.index, () => m);
  }
  return rows;
}

/// Whether an unfinished group whose parts arrived at [ats] has timed out.
bool _expired(Iterable<DateTime> ats, int have, int total, DateTime now) {
  if (have >= total) return false;
  final newest = ats.reduce((a, b) => a.isAfter(b) ? a : b);
  return now.difference(newest) > kPartTimeout;
}

/// One row of a chat thread.
sealed class ChatItem {
  const ChatItem();

  /// When the row sorts (its first message).
  DateTime get at;

  /// Sent by us.
  bool get outgoing;
}

/// An ordinary message, or a part that could not be grouped.
class SingleItem extends ChatItem {
  /// Wraps [message].
  const SingleItem(this.message);

  /// The message.
  final ChatMessage message;

  @override
  DateTime get at => message.at;

  @override
  bool get outgoing => message.outgoing;
}

/// The parts of one long message, shown as one bubble.
class LongMessageItem extends ChatItem {
  /// Creates the row.
  LongMessageItem({required this.total, required this.parts, this.expired = false});

  /// How many parts the message has.
  final int total;

  /// Unfinished, and no part has come for [kPartTimeout]: the gaps are lost.
  final bool expired;

  /// The parts received or sent so far, by 1-based index.
  final Map<int, ChatMessage> parts;

  @override
  DateTime get at => parts.values.map((m) => m.at).reduce((a, b) => a.isBefore(b) ? a : b);

  @override
  bool get outgoing => parts.values.first.outgoing;

  /// Indices not received (or not written) yet.
  List<int> get missing => [
    for (var i = 1; i <= total; i++)
      if (!parts.containsKey(i)) i,
  ];

  /// The whole text, with a marker where a part is missing.
  String get text =>
      joinParts(total, (i) => parts[i] == null ? null : parsePart(parts[i]!.text)!.body, expired: expired);

  /// The weakest state among the parts: failed, then pending, sent, delivered.
  MsgState get state {
    final states = parts.values.map((m) => m.state).toSet();
    for (final s in const [MsgState.failed, MsgState.pending, MsgState.sent]) {
      if (states.contains(s)) return s;
    }
    return MsgState.delivered;
  }

  /// The first failure, if any part failed.
  String? get error => parts.values.map((m) => m.error).firstWhere((e) => e != null, orElse: () => null);

  /// Whether a part still waits in the node's store for the other node to be
  /// heard ([ChatMessage.held]).
  bool get held => parts.values.any((m) => m.state == MsgState.sent && m.held);

  /// Whether a part waits on the phone for the node to learn the other node's
  /// key ([ChatMessage.awaitingKey]).
  bool get awaitingKey => parts.values.any((m) => m.state == MsgState.pending && m.awaitingKey);

  /// Whether any part was held while no app was connected.
  bool get replayed => parts.values.any((m) => m.replayed);

  /// The weakest signal among the parts that carry one: the link is only as
  /// good as its worst hop. Null if none do.
  int? get rssiDbm {
    int? worst;
    for (final m in parts.values) {
      final d = m.rssiDbm;
      if (d != null && (worst == null || d < worst)) worst = d;
    }
    return worst;
  }

  /// The most relays any part passed through; null if none say.
  int? get relays {
    int? most;
    for (final m in parts.values) {
      final n = m.relays;
      if (n != null && (most == null || n > most)) most = n;
    }
    return most;
  }
}

/// [thread] (oldest first) as display rows (oldest first). Tagged parts with the
/// same sender direction, tag and total, within [kPartWindow] of the group's
/// first part, become one [LongMessageItem] placed where its first part was. A
/// part seen again with the same text is dropped; the same index with other
/// text starts a new message. Anything else stays a [SingleItem]. An unfinished
/// group whose newest part is more than [kPartTimeout] before [now] is
/// [LongMessageItem.expired].
List<ChatItem> groupThread(List<ChatMessage> thread, {DateTime? now}) {
  final at = now ?? DateTime.now();
  return [
    for (final (single, total, parts) in _groupParts<ChatMessage>(
      thread,
      textOf: (m) => m.text,
      atOf: (m) => m.at,
      senderOf: (m) => m.outgoing ? 'me' : 'them',
    ))
      single != null
          ? SingleItem(single)
          : LongMessageItem(
              total: total,
              parts: parts,
              expired: _expired(parts.values.map((m) => m.at), parts.length, total, at),
            ),
  ];
}

/// One row of a channel thread: a message, or the parts of a long one from
/// one sender. Underneath the parts stay separate [ChannelMessage]s.
class ChannelRow {
  /// An ordinary message.
  ChannelRow.single(ChannelMessage m) : total = 1, parts = {1: m}, expired = false, long = false;

  /// The parts of one long message.
  ChannelRow.long({required this.total, required this.parts, this.expired = false}) : long = true;

  /// Whether this is a long message joined from parts.
  final bool long;

  /// How many parts it has (1 for an ordinary message).
  final int total;

  /// The parts received or sent so far, by 1-based index.
  final Map<int, ChannelMessage> parts;

  /// See [LongMessageItem.expired].
  final bool expired;

  /// The earliest part: who sent it, when, and the row's identity.
  ChannelMessage get first => parts.values.reduce((a, b) => b.at.isBefore(a.at) ? b : a);

  /// Indices not received yet.
  List<int> get missing => [
    for (var i = 1; i <= total; i++)
      if (!parts.containsKey(i)) i,
  ];

  /// The text: the message, or the parts joined with markers for gaps.
  String get text => long
      ? joinParts(total, (i) => parts[i] == null ? null : parsePart(parts[i]!.text)!.body, expired: expired)
      : first.text;

  /// The weakest state among the parts.
  MsgState get state {
    final states = parts.values.map((m) => m.state).toSet();
    for (final s in const [MsgState.failed, MsgState.pending, MsgState.sent]) {
      if (states.contains(s)) return s;
    }
    return MsgState.delivered;
  }

  /// The first failure, if any part failed.
  String? get error => parts.values.map((m) => m.error).firstWhere((e) => e != null, orElse: () => null);

  /// Whether any part was held while no app was connected.
  bool get replayed => parts.values.any((m) => m.replayed);

  /// The weakest signal among the parts that carry one.
  int? get rssiDbm {
    int? worst;
    for (final m in parts.values) {
      final d = m.rssiDbm;
      if (d != null && (worst == null || d < worst)) worst = d;
    }
    return worst;
  }
}

/// [thread] (oldest first) as channel rows: as [groupThread], with parts told
/// apart by sender, since many nodes write in one channel.
List<ChannelRow> groupChannel(List<ChannelMessage> thread, {DateTime? now}) {
  final at = now ?? DateTime.now();
  return [
    for (final (single, total, parts) in _groupParts<ChannelMessage>(
      thread,
      textOf: (m) => m.text,
      atOf: (m) => m.at,
      senderOf: (m) => m.outgoing ? 'me' : '${m.src}',
    ))
      single != null
          ? ChannelRow.single(single)
          : ChannelRow.long(
              total: total,
              parts: parts,
              expired: _expired(parts.values.map((m) => m.at), parts.length, total, at),
            ),
  ];
}
