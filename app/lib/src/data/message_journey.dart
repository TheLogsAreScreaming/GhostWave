/// "Where is my message?": a DM's journey as plain lines, for the details sheet.
library;

import 'models.dart';

/// How a line is drawn.
enum JourneyMark {
  /// Happened.
  done,

  /// Where it is now, still on its way.
  waiting,

  /// It arrived.
  arrived,

  /// It stopped.
  problem,
}

/// One line of the timeline.
class JourneyLine {
  /// Creates a line.
  const JourneyLine(this.mark, this.title, {this.at, this.detail});

  /// How to draw it.
  final JourneyMark mark;

  /// What happened, or what it is waiting for.
  final String title;

  /// When; null for a "now" line or a time that was never recorded.
  final DateTime? at;

  /// More, or what the user can do.
  final String? detail;
}

/// The timeline of [m], oldest first, ending with where it is now.
///
/// [peer] is the other node's name, [linkUp] whether a radio is connected, and
/// [signal] words a receipt's signal (e.g. "-92 dBm, fair").
List<JourneyLine> journeyOf(
  ChatMessage m, {
  required String peer,
  required bool linkUp,
  required String Function(int dbm) signal,
}) {
  if (!m.outgoing) {
    return [
      JourneyLine(
        JourneyMark.arrived,
        m.replayed ? 'Your radio kept it until this app connected' : 'Received from $peer',
        at: m.at,
        detail: m.rssiDbm == null ? null : 'Last hop heard at ${signal(m.rssiDbm!)}',
      ),
    ];
  }
  final lines = <JourneyLine>[JourneyLine(JourneyMark.done, 'Written on this phone', at: m.at)];
  for (final s in m.journey) {
    lines.add(switch (s.kind) {
      JourneyKind.waitingForKey => JourneyLine(
        JourneyMark.done,
        "Your radio asked for $peer's key",
        at: s.at,
        detail: 'A message can only be locked for them once their key is known.',
      ),
      JourneyKind.accepted => JourneyLine(JourneyMark.done, 'Your radio sent it to the mesh', at: s.at),
      JourneyKind.heldByRadio => JourneyLine(
        JourneyMark.done,
        'Your radio took it and is keeping it',
        at: s.at,
        detail: 'It has not heard $peer lately, so it waits to send until it does.',
      ),
      JourneyKind.delivered => JourneyLine(
        JourneyMark.arrived,
        "Delivered: $peer's radio confirmed it",
        at: s.at,
        detail: _took(m.at, s.at, m.rssiDbm == null ? null : 'Receipt heard at ${signal(m.rssiDbm!)}'),
      ),
      JourneyKind.failed => JourneyLine(JourneyMark.problem, 'Your radio refused it', at: s.at, detail: s.note),
      JourneyKind.cancelled => JourneyLine(JourneyMark.problem, 'You cancelled sending', at: s.at, detail: s.note),
      JourneyKind.retried => JourneyLine(JourneyMark.done, 'Queued to send again', at: s.at),
    });
  }
  // Older messages have no recorded steps: say what is known without a time.
  final logged = m.journey.isNotEmpty;
  switch (m.state) {
    case MsgState.pending:
      lines.add(
        !linkUp
            ? const JourneyLine(
                JourneyMark.waiting,
                'Waiting on this phone',
                detail: 'No radio is connected. It is sent by itself as soon as one is.',
              )
            : m.awaitingKey
            ? JourneyLine(
                JourneyMark.waiting,
                "Waiting for $peer's key",
                detail: 'It goes out by itself when their radio answers. Nothing to do but wait, or move closer.',
              )
            : const JourneyLine(JourneyMark.waiting, 'Handing it to your radio'),
      );
    case MsgState.sent:
      if (!logged) {
        lines.add(
          JourneyLine(
            JourneyMark.done,
            m.held ? 'Your radio took it and is keeping it' : 'Your radio sent it to the mesh',
          ),
        );
      }
      lines.add(
        m.held
            ? JourneyLine(
                JourneyMark.waiting,
                'Waiting for your radio to hear $peer',
                detail: 'Keep your radio on. You can cancel sending from the message menu.',
              )
            : JourneyLine(
                JourneyMark.waiting,
                "Waiting for $peer's radio to confirm",
                detail: 'Other radios may be passing it along. No confirmation yet does not mean it failed.',
              ),
      );
    case MsgState.delivered:
      if (!logged) {
        lines.add(
          JourneyLine(
            JourneyMark.arrived,
            "Delivered: $peer's radio confirmed it",
            detail: m.rssiDbm == null ? null : 'Receipt heard at ${signal(m.rssiDbm!)}',
          ),
        );
      }
    case MsgState.failed:
      if (!logged) lines.add(JourneyLine(JourneyMark.problem, 'Not sent', detail: m.error));
  }
  return lines;
}

String? _took(DateTime from, DateTime to, String? rest) {
  final d = to.difference(from);
  final took = d.isNegative
      ? null
      : d.inSeconds < 90
      ? 'Took ${d.inSeconds} s'
      : d.inMinutes < 90
      ? 'Took ${d.inMinutes} min'
      : 'Took ${d.inHours} h';
  final parts = [?took, ?rest];
  return parts.isEmpty ? null : parts.join(' · ');
}
