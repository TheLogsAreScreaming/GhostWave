import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/mesh_controller.dart';
import '../app/providers.dart';
import '../data/message_journey.dart';
import '../data/models.dart';
import 'format.dart';
import 'theme.dart';

/// Shows where [message] is on its way to [peer], step by step. The sheet
/// follows the message while it is open, so a delivery shows up as it happens.
Future<void> showMessageJourney(BuildContext context, {required ChatMessage message, required String peer}) =>
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => Consumer(
        builder: (context, ref, _) {
          final thread = ref.watch(meshProvider.select((m) => m.messages[message.peer]));
          final now = !message.outgoing
              ? message
              : thread?.where((x) => x.outgoing && x.clientMsgId == message.clientMsgId).firstOrNull ?? message;
          return MessageJourneySheet(
            lines: journeyOf(now, peer: peer, linkUp: ref.watch(sessionProvider) != null, signal: signalText),
            outgoing: message.outgoing,
          );
        },
      ),
    );

/// The timeline itself.
class MessageJourneySheet extends StatelessWidget {
  /// Creates the sheet.
  const MessageJourneySheet({required this.lines, required this.outgoing, super.key});

  /// From [journeyOf], oldest first.
  final List<JourneyLine> lines;

  /// Whether the message is ours.
  final bool outgoing;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.8),
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(GwSpace.lg, 0, GwSpace.lg, GwSpace.lg),
          children: [
            Semantics(header: true, child: Text(outgoing ? 'Where is it?' : 'How it got here', style: text.titleLarge)),
            const SizedBox(height: GwSpace.md),
            for (final (i, l) in lines.indexed) _Step(line: l, last: i == lines.length - 1, text: text, scheme: scheme),
          ],
        ),
      ),
    );
  }
}

class _Step extends StatelessWidget {
  const _Step({required this.line, required this.last, required this.text, required this.scheme});

  final JourneyLine line;
  final bool last;
  final TextTheme text;
  final ColorScheme scheme;

  @override
  Widget build(BuildContext context) {
    // icon, word and tint together: never colour alone
    final (IconData icon, Color color, String word) = switch (line.mark) {
      JourneyMark.done => (Icons.check_circle_outline, GwColors.mutedText, 'Done'),
      JourneyMark.waiting => (Icons.hourglass_top, GwColors.accentText, 'Now'),
      JourneyMark.arrived => (Icons.done_all, GwColors.success, 'Arrived'),
      JourneyMark.problem => (Icons.error_outline, scheme.error, 'Stopped'),
    };
    final when = line.at == null ? null : clockTimeWithSeconds(line.at!);
    return Semantics(
      container: true,
      label: '$word: ${line.title}${when == null ? '' : ', $when'}${line.detail == null ? '' : '. ${line.detail}'}',
      excludeSemantics: true,
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Column(
              children: [
                Icon(icon, color: color, size: 22),
                if (!last) Expanded(child: Container(width: 2, color: GwColors.mutedText.withValues(alpha: 0.35))),
              ],
            ),
            const SizedBox(width: GwSpace.md),
            Expanded(
              child: Padding(
                padding: EdgeInsets.only(bottom: last ? 0 : GwSpace.lg),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(line.title, style: text.bodyLarge),
                    if (when != null) Text(when, style: text.labelMedium?.copyWith(color: GwColors.mutedText)),
                    if (line.detail case final d?)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(d, style: text.bodyMedium?.copyWith(color: GwColors.mutedText)),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
