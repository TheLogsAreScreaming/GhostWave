import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/get_started.dart';
import 'add_contact_screen.dart';
import 'backup_screen.dart';
import 'coverage_screen.dart';
import 'error_log_screen.dart';
import 'field_tools_screen.dart';
import 'mesh_health_screen.dart';
import 'my_radios_screen.dart';
import 'node_journal_screen.dart';
import 'offline_maps_screen.dart';
import 'sarneg_screen.dart';
import 'theme.dart';
import 'timeline_screen.dart';
import 'trip_screen.dart';
import 'waypoint_screens.dart';
import 'widgets.dart';

/// One tool: what it is called, what it does, and the screen it opens.
typedef _Tool = (IconData icon, String title, String detail, Widget Function() open);

final List<(String, List<_Tool>)> _sections = [
  (
    'Check the mesh',
    [
      (Icons.monitor_heart_outlined, 'Mesh health', 'Nodes heard, messages delivered, signal', MeshHealthScreen.new),
      (Icons.science_outlined, 'Field tests', 'Record delivery and signal while you test', FieldToolsScreen.new),
      (Icons.radar_outlined, 'Coverage walk', 'Ping a node as you walk and map where it reaches', CoverageScreen.new),
    ],
  ),
  (
    'Trips and places',
    [
      (Icons.hiking, 'Trip and check-ins', 'Who to check in with, and when', TripScreen.new),
      (Icons.push_pin_outlined, 'Waypoints', 'Camp, water, hazards, meeting points', WaypointsScreen.new),
      (Icons.download_for_offline_outlined, 'Offline maps', 'Save map areas for no signal', OfflineMapsScreen.new),
      (Icons.key_outlined, 'SARNEG code words', 'Send grid positions as code words', SarnegScreen.new),
    ],
  ),
  (
    'History',
    [
      (Icons.timeline, 'Timeline', 'What happened on the mesh, hour by hour', TimelineScreen.new),
      (Icons.menu_book_outlined, 'Node journal', 'Every node heard, when and how', NodeJournalScreen.new),
    ],
  ),
  (
    'Your data',
    [
      (Icons.backup_outlined, 'Backup and restore', 'An encrypted file of contacts and settings', BackupScreen.new),
      (
        Icons.bug_report_outlined,
        'Error log',
        'Problems the app ran into, to share if you ask for help',
        ErrorLogScreen.new,
      ),
    ],
  ),
];

/// Every tool in one place, with a Get started checklist on top until it is
/// done or hidden.
class ToolsScreen extends ConsumerWidget {
  /// Creates the screen.
  const ToolsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hidden = ref.watch(getStartedHiddenProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('Tools')),
      body: ReadableWidth(
        maxWidth: 760,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(GwSpace.md, GwSpace.md, GwSpace.md, GwSpace.xl),
          children: [
            if (!hidden) const GetStartedCard(),
            for (final (label, tools) in _sections) ...[
              SectionLabel(label),
              Card(
                child: Column(
                  children: [
                    for (final (icon, title, detail, open) in tools)
                      ListTile(
                        leading: Icon(icon, color: GwColors.accentText),
                        title: Text(title),
                        subtitle: Text(detail),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => open())),
                      ),
                  ],
                ),
              ),
            ],
            if (hidden)
              TextButton(
                onPressed: () => ref.read(getStartedHiddenProvider.notifier).set(false),
                child: const Text('Show the Get started checklist'),
              ),
          ],
        ),
      ),
    );
  }
}

/// The first steps, ticked as the app sees them done.
class GetStartedCard extends ConsumerWidget {
  /// Creates the card.
  const GetStartedCard({super.key});

  Widget? _screenFor(GetStartedStep s) => switch (s) {
    GetStartedStep.connect => const MyRadiosScreen(),
    GetStartedStep.contact => const AddContactScreen(),
    GetStartedStep.channel => const AddContactScreen(channelsFirst: true),
    GetStartedStep.backup => const BackupScreen(),
    GetStartedStep.message => null, // from a chat: no single screen to open
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final done = ref.watch(getStartedProvider);
    final total = GetStartedStep.values.length;
    final all = done.length == total;
    final text = Theme.of(context).textTheme;
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: GwSpace.sm),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ListTile(
              title: Text('Get started', style: text.titleMedium),
              subtitle: Text(all ? 'All done. You are set up.' : '${done.length} of $total done'),
              trailing: TextButton(
                onPressed: () => ref.read(getStartedHiddenProvider.notifier).set(true),
                child: const Text('Hide'),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: GwSpace.md),
              child: LinearProgressIndicator(
                value: done.length / total,
                semanticsLabel: 'Get started progress, ${done.length} of $total steps done',
                semanticsValue: '${(done.length * 100 / total).round()}',
              ),
            ),
            for (final s in GetStartedStep.values)
              Builder(
                builder: (context) {
                  final ok = done.contains(s);
                  final screen = _screenFor(s);
                  return ListTile(
                    leading: Icon(
                      ok ? Icons.check_circle : Icons.radio_button_unchecked,
                      color: ok ? GwColors.success : GwColors.mutedText,
                      semanticLabel: ok ? 'done' : 'to do',
                    ),
                    title: Text(s.title),
                    subtitle: ok ? null : Text(s.hint),
                    trailing: !ok && screen != null ? const Icon(Icons.chevron_right) : null,
                    onTap: !ok && screen != null
                        ? () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => screen))
                        : null,
                  );
                },
              ),
          ],
        ),
      ),
    );
  }
}
