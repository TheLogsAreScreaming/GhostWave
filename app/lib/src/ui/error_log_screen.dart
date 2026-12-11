import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/crash_log.dart';
import 'settings_screen.dart' show packageInfoProvider;
import 'theme.dart';
import 'widgets.dart';

/// The errors the app kept on this phone, to copy into a problem report.
class ErrorLogScreen extends ConsumerStatefulWidget {
  /// Creates the screen.
  const ErrorLogScreen({super.key});

  @override
  ConsumerState<ErrorLogScreen> createState() => _ErrorLogScreenState();
}

class _ErrorLogScreenState extends ConsumerState<ErrorLogScreen> {
  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Error log copied')));
  }

  Future<void> _clear(CrashLog log) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Clear the error log?'),
        content: const Text('Deletes the recorded errors on this phone.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('Clear')),
        ],
      ),
    );
    if (ok != true) return;
    log.clear();
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final log = ref.watch(crashLogProvider);
    final entries = log?.read() ?? const <CrashEntry>[];
    final version = ref.watch(packageInfoProvider).value?.version ?? '';
    final text = log?.report(version: version) ?? '';
    return Scaffold(
      appBar: AppBar(title: const Text('Error log')),
      body: ReadableWidth(
        maxWidth: 760,
        child: ListView(
          padding: const EdgeInsets.all(GwSpace.md),
          children: [
            SignalPanel(
              icon: Icons.bug_report_outlined,
              title: entries.isEmpty
                  ? 'No errors recorded'
                  : '${entries.length} error${entries.length == 1 ? '' : 's'} recorded',
              detail:
                  'When something in the app goes wrong, what failed and where in the code is kept here (the last '
                  '30). Nothing is sent anywhere. To report a problem, copy the log and paste it into your report.',
            ),
            if (entries.isNotEmpty) ...[
              const SizedBox(height: GwSpace.md),
              Wrap(
                spacing: GwSpace.sm,
                runSpacing: GwSpace.sm,
                children: [
                  FilledButton.icon(
                    onPressed: () => unawaited(_copy(text)),
                    icon: const Icon(Icons.copy),
                    label: const Text('Copy'),
                  ),
                  OutlinedButton.icon(
                    onPressed: log == null ? null : () => unawaited(_clear(log)),
                    icon: const Icon(Icons.delete_outline),
                    label: const Text('Clear'),
                  ),
                ],
              ),
              const SizedBox(height: GwSpace.md),
              SelectableText(text, style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
            ],
          ],
        ),
      ),
    );
  }
}
