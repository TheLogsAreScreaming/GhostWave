import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/mesh_controller.dart';
import '../data/mesh_health.dart';
import 'theme.dart';
import 'widgets.dart';

/// How the mesh looks from here: nodes heard, messages delivered, signal of
/// the nodes heard directly. Worked out from what the app already keeps.
class MeshHealthScreen extends ConsumerWidget {
  /// Creates the screen.
  const MeshHealthScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mesh = ref.watch(meshProvider);
    final now = ref.read(clockProvider)();
    final h = MeshHealth.of(
      now: now,
      messages: mesh.messages,
      channelMessages: mesh.channelMessages,
      journal: mesh.journal,
      neighbors: mesh.neighbors,
    );
    final (verdict, reason) = h.verdict;
    String pct(double? r) => r == null ? 'none yet' : '${(r * 100).round()}%';
    String of(({int delivered, int failed}) o) =>
        o.delivered + o.failed == 0 ? 'no direct messages' : '${o.delivered} of ${o.delivered + o.failed} delivered';
    final median = h.medianRssi;
    return Scaffold(
      appBar: AppBar(title: const Text('Mesh health')),
      body: ReadableWidth(
        maxWidth: 760,
        child: ListView(
          padding: const EdgeInsets.all(GwSpace.md),
          children: [
            _VerdictCard(verdict: verdict, reason: reason),
            const SectionLabel('Nodes'),
            _Rows([
              ('Heard in the last hour', '${h.heardLastHour}'),
              ('Heard in the last 24 hours', '${h.heardLastDay}'),
              ('Heard directly now (last 30 min)', '${h.directNow}'),
              ('In the node journal', '${h.known}'),
            ]),
            const SectionLabel('Messages'),
            _Rows([
              ('Direct, last 24 hours', pct(MeshHealth.rate(h.day))),
              ('', of(h.day)),
              ('Direct, last 7 days', pct(MeshHealth.rate(h.week))),
              ('', of(h.week)),
              ('Channel messages, last 24 hours', '${h.channelMessagesDay}'),
            ]),
            const SectionLabel('Signal of nodes heard directly'),
            if (h.direct.isEmpty)
              const Card(
                child: ListTile(title: Text('No direct beacons with a signal reading in the last 30 minutes.')),
              )
            else ...[
              _Rows([
                ('Middle signal', '$median dBm'),
                ('Weak (below $kWeakSignalDbm dBm)', '${h.weakCount} of ${h.direct.length}'),
              ]),
              Card(
                child: Column(
                  children: [
                    for (final d in h.direct)
                      ListTile(
                        dense: true,
                        title: Text(mesh.nameOf(d.nodeId)),
                        trailing: Text(
                          '${d.rssiDbm} dBm',
                          style: TextStyle(
                            color: d.rssiDbm < kWeakSignalDbm ? GwColors.errorText : GwColors.text,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: GwSpace.md),
            Text(
              'Worked out on this phone from what the app has heard and sent. Nothing is sent to measure it. '
              'Messages still on their way are not counted.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: GwColors.mutedText),
            ),
          ],
        ),
      ),
    );
  }
}

class _VerdictCard extends StatelessWidget {
  const _VerdictCard({required this.verdict, required this.reason});

  final HealthVerdict verdict;
  final String reason;

  @override
  Widget build(BuildContext context) {
    // the word and the icon carry the meaning; colour only repeats it
    final (word, icon, colour) = switch (verdict) {
      HealthVerdict.good => ('Good', Icons.check_circle_outline, GwColors.success),
      HealthVerdict.fair => ('Fair', Icons.error_outline, GwColors.tertiary),
      HealthVerdict.poor => ('Poor', Icons.cancel_outlined, GwColors.errorText),
      HealthVerdict.unknown => ('Not enough to go on', Icons.help_outline, GwColors.mutedText),
    };
    return Semantics(
      container: true,
      label: 'Mesh health: $word. $reason',
      excludeSemantics: true,
      child: Card(
        child: Padding(
          padding: const EdgeInsets.all(GwSpace.md),
          child: Row(
            children: [
              Icon(icon, size: 40, color: colour),
              const SizedBox(width: GwSpace.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(word, style: Theme.of(context).textTheme.headlineSmall?.copyWith(color: colour)),
                    const SizedBox(height: GwSpace.xs),
                    Text(reason),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Rows extends StatelessWidget {
  const _Rows(this.rows);

  final List<(String, String)> rows;

  @override
  Widget build(BuildContext context) => Card(
    child: Column(
      children: [
        for (final (label, value) in rows)
          label.isEmpty
              ? Padding(
                  padding: const EdgeInsets.fromLTRB(GwSpace.md, 0, GwSpace.md, GwSpace.sm),
                  child: Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: Text(value, style: TextStyle(color: GwColors.mutedText)),
                  ),
                )
              : ListTile(
                  dense: true,
                  title: Text(label),
                  trailing: Text(value, style: const TextStyle(fontFeatures: [FontFeature.tabularFigures()])),
                ),
      ],
    ),
  );
}
