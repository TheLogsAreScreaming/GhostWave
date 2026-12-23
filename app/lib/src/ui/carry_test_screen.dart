import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/backup.dart';
import '../app/carry_test_controller.dart';
import '../app/field_reports_controller.dart';
import '../app/mesh_controller.dart';
import '../app/providers.dart';
import '../data/carry_test.dart';
import '../data/field_reports.dart';
import 'export_file.dart';
import 'format.dart';
import 'settings_screen.dart' show packageInfoProvider;
import 'theme.dart';
import 'widgets.dart';

/// Carry test, before it starts: what it does, and who to run it with.
class CarryTestStartScreen extends ConsumerWidget {
  /// Creates the screen.
  const CarryTestStartScreen({super.key});

  void _start(BuildContext context, WidgetRef ref, int peer) {
    final id = ref.read(carryTestProvider.notifier).start(peer);
    if (id == null) return;
    unawaited(
      Navigator.pushReplacement<void, void>(context, MaterialPageRoute(builder: (_) => CarryTestScreen(reportId: id))),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mesh = ref.watch(meshProvider);
    final connected = ref.watch(sessionProvider) != null;
    final error = ref.watch(carryTestProvider.select((s) => s.error));
    final contacts = mesh.contacts.values.toList()
      ..sort((a, b) => mesh.nameOf(a.nodeId).toLowerCase().compareTo(mesh.nameOf(b.nodeId).toLowerCase()));
    return Scaffold(
      appBar: AppBar(title: const Text('Carry test')),
      body: SafeArea(
        child: ReadableWidth(
          child: ListView(
            padding: const EdgeInsets.all(GwSpace.lg),
            children: [
              const Text(
                'This test shows a message getting across a gap in coverage. You need a second radio that '
                'you can carry away or switch off, and it must be one of your contacts.',
              ),
              const SizedBox(height: GwSpace.sm),
              const Text(
                'The app pings the contact, waits until a ping goes unanswered, sends a short test message, '
                'and records when it is delivered after the radio comes back.',
              ),
              const SizedBox(height: GwSpace.sm),
              const Text(
                'This test transmits: one ping every 30 seconds while it waits for the gap, and one message '
                'that reads "Carry test" with the time. The contact sees that message.',
              ),
              if (!connected) const _Notice('Not connected. Connect to a radio to start.'),
              if (error != null) _Notice(error),
              const SectionLabel('Pick a contact'),
              if (contacts.isEmpty)
                const Text('No contacts yet. Add the other radio as a contact first.')
              else
                for (final c in contacts)
                  Card(
                    child: ListTile(
                      leading: const Icon(Icons.person_outline),
                      title: Text(mesh.nameOf(c.nodeId)),
                      subtitle: const Text('Start the test with this contact'),
                      trailing: const Icon(Icons.chevron_right),
                      enabled: connected,
                      onTap: () => _start(context, ref, c.nodeId),
                    ),
                  ),
            ],
          ),
        ),
      ),
    );
  }
}

/// One carry test: its steps, what to do now, and the result.
class CarryTestScreen extends ConsumerStatefulWidget {
  /// Opens the test saved in report [reportId].
  const CarryTestScreen({required this.reportId, super.key});

  /// Which report.
  final String reportId;

  @override
  ConsumerState<CarryTestScreen> createState() => _CarryTestScreenState();
}

class _CarryTestScreenState extends ConsumerState<CarryTestScreen> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    // providers must not change while the tree is being built
    scheduleMicrotask(() {
      if (mounted) ref.read(carryTestProvider.notifier).resume(widget.reportId);
    });
    // keeps "so long since the first unanswered ping" current
    _tick = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  Future<bool> _confirm(String title, String body, String action) async =>
      await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('Keep')),
            FilledButton(onPressed: () => Navigator.pop(dialog, true), child: Text(action)),
          ],
        ),
      ) ==
      true;

  Future<void> _cancel(CarryTest t) async {
    final go = await _confirm(
      'Cancel this test?',
      t.sentAt == null
          ? 'The test stops here and is saved as cancelled.'
          : 'The app stops watching for the delivery and saves the test as cancelled. '
                'The test message itself stays in the chat with ${t.peerName}.',
      'Cancel test',
    );
    if (go && mounted) ref.read(carryTestProvider.notifier).cancel(widget.reportId);
  }

  Future<void> _delete(FieldReport r) async {
    final go = await _confirm(
      'Delete "${r.name}"?',
      'The test and its result are removed from this phone. Export it first to keep a copy.',
      'Delete',
    );
    if (!go || !mounted) return;
    ref.read(carryTestProvider.notifier).forget(r.id);
    ref.read(fieldReportsProvider.notifier).delete(r.id);
    Navigator.pop(context);
  }

  Future<void> _export(FieldReport r) {
    final version = ref.read(packageInfoProvider).value?.version ?? 'unknown';
    final text = r.exportJson(appVersion: version, now: DateTime.now());
    return saveTextExport(context, ref, r.fileName, text, 'Report');
  }

  @override
  Widget build(BuildContext context) {
    final r = ref.watch(fieldReportsProvider.select((s) => s.byId(widget.reportId)));
    final t = r == null ? null : carryTestOf(r);
    if (r == null || t == null) {
      return Scaffold(
        appBar: AppBar(),
        body: const Center(child: Text('This test was deleted.')),
      );
    }
    final run = ref.watch(carryTestProvider);
    // rebuilt when the chat changes, so a deleted test message is noticed
    ref.watch(meshProvider.select((m) => m.messages[t.peer]));
    final active = run.activeId == r.id;
    final now = ref.watch(clockProvider)();
    final theme = Theme.of(context);
    final steps = carrySteps(t);
    return Scaffold(
      appBar: AppBar(
        title: Text(r.name),
        actions: [
          IconButton(tooltip: 'Delete test', icon: const Icon(Icons.delete_outline), onPressed: () => _delete(r)),
        ],
      ),
      body: SafeArea(
        child: ReadableWidth(
          child: ListView(
            padding: const EdgeInsets.all(GwSpace.lg),
            children: [
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(GwSpace.lg),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          ExcludeSemantics(child: Icon(_outcomeIcon(t.outcome))),
                          const SizedBox(width: GwSpace.md),
                          Expanded(
                            child: Semantics(
                              header: true,
                              // only the headline is announced when it changes, not the running time
                              liveRegion: true,
                              child: Text(carryHeadline(t), style: theme.textTheme.titleLarge),
                            ),
                          ),
                        ],
                      ),
                      for (final line in _nowLines(t, run, active: active, now: now))
                        Padding(
                          padding: const EdgeInsets.only(top: GwSpace.sm),
                          child: Text(line),
                        ),
                    ],
                  ),
                ),
              ),
              if (active && run.error != null) _Notice(run.error!),
              if (t.phase == CarryPhase.watching && !ref.read(carryTestProvider.notifier).hasMessage(t))
                const _Notice(
                  'The test message is no longer in the chat, so the app cannot read its delivery. '
                  'Cancel this test and start a new one.',
                ),
              const SizedBox(height: GwSpace.md),
              Wrap(
                spacing: GwSpace.sm,
                runSpacing: GwSpace.sm,
                children: [
                  if (t.phase == CarryPhase.checkingLink)
                    FilledButton.icon(
                      icon: const Icon(Icons.compare_arrows),
                      label: Text(run.pinging && active ? 'Pinging…' : 'Ping again'),
                      onPressed: run.pinging ? null : () => ref.read(carryTestProvider.notifier).pingNow(r.id),
                    ),
                  if (t.phase == CarryPhase.waitingForGap)
                    FilledButton.icon(
                      icon: const Icon(Icons.portable_wifi_off),
                      label: Text(
                        run.pinging && active
                            ? 'Pinging…'
                            : run.paused && active
                            ? 'Keep pinging'
                            : "It's out of reach now",
                      ),
                      onPressed: run.pinging ? null : () => ref.read(carryTestProvider.notifier).pingNow(r.id),
                    ),
                  if (!t.finished)
                    OutlinedButton.icon(
                      icon: const Icon(Icons.close),
                      label: const Text('Cancel test'),
                      onPressed: () => _cancel(t),
                    ),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.ios_share),
                    label: Text(ref.watch(backupFilesProvider).supported ? 'Export report' : 'Copy report'),
                    onPressed: () => _export(r),
                  ),
                ],
              ),
              const SectionLabel('Steps'),
              for (var i = 0; i < steps.length; i++) _StepRow(number: i + 1, step: steps[i]),
              const SizedBox(height: GwSpace.md),
              Text(
                'Started ${clockTime(t.startedAt.toLocal(), now: now)}. Exports include the contact\'s name and '
                'node ID, the times above and the signal of the first ping.',
                style: theme.textTheme.bodySmall,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// What is happening and what to do, for the card under the headline.
  List<String> _nowLines(CarryTest t, CarryRunState run, {required bool active, required DateTime now}) {
    final name = t.peerName;
    switch (t.phase) {
      case CarryPhase.checkingLink:
        return [
          'Keep $name\'s radio on and in reach. The test starts from one answered ping, so the app knows '
              'the link worked to begin with.',
          if (run.pinging && active) 'Waiting for an answer. This takes up to 10 seconds.',
        ];
      case CarryPhase.waitingForGap:
        return [
          if (t.forwardDbm case final f?) '$name heard your ping at ${signalText(f)}.',
          if (t.reverseDbm case final r?) 'Your radio heard $name at ${signalText(r)}.',
          'Now take $name\'s radio out of reach, or switch it off.',
          'The app pings every 30 seconds until a ping goes unanswered. Only then is the gap confirmed and '
              'the test message sent. Press the button to ping right away.',
          if (t.pings > 0 && t.lastAnswerAt != null)
            '$name still answers. Last answer at ${clockTimeWithSeconds(t.lastAnswerAt!.toLocal(), now: now)}, '
                '${t.pings} ${t.pings == 1 ? 'ping' : 'pings'} sent.',
          if (run.pinging && active) 'Waiting for an answer. This takes up to 10 seconds.',
          if (run.paused && active)
            'Pinging stopped after $kCarryMaxPings pings, to keep the channel free. Press Keep pinging to go on.',
        ];
      case CarryPhase.readyToSend:
        return ['$name did not answer. Sending the test message.'];
      case CarryPhase.watching:
      case CarryPhase.done:
        return carryLines(t, now: now);
    }
  }
}

IconData _outcomeIcon(CarryOutcome o) => switch (o) {
  CarryOutcome.carried => Icons.check_circle_outline,
  CarryOutcome.noGap => Icons.info_outline,
  CarryOutcome.waiting => Icons.hourglass_empty,
  CarryOutcome.notSent => Icons.error_outline,
  CarryOutcome.cancelled => Icons.cancel_outlined,
  CarryOutcome.settingUp => Icons.sync,
};

/// One step of the checklist: its number, its state as an icon and a word,
/// and what was measured.
class _StepRow extends StatelessWidget {
  const _StepRow({required this.number, required this.step});

  final int number;
  final CarryStep step;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final icon = switch (step.state) {
      CarryStepState.done => Icons.check_circle,
      CarryStepState.current => Icons.radio_button_checked,
      CarryStepState.todo => Icons.radio_button_unchecked,
      CarryStepState.skipped => Icons.remove_circle_outline,
    };
    return MergeSemantics(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: GwSpace.sm),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ExcludeSemantics(child: Icon(icon)),
            const SizedBox(width: GwSpace.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('$number. ${step.title}', style: theme.textTheme.titleSmall),
                  Text(step.stateWord, style: theme.textTheme.bodySmall),
                  if (step.detail case final d?) Text(d),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: GwSpace.md),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(Icons.warning_amber_rounded, color: Theme.of(context).colorScheme.error),
        const SizedBox(width: GwSpace.sm),
        Expanded(child: Text(text)),
      ],
    ),
  );
}
