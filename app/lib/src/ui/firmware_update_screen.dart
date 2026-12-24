import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/firmware_updater.dart';
import '../app/providers.dart';
import '../data/firmware_update.dart';
import 'theme.dart';
import 'widgets.dart';

/// Updates the connected radio's firmware over the link it is already on
/// (node protocol 1.21): looks for a newer release, sends it, and reports
/// which firmware the radio comes back running.
class FirmwareUpdateScreen extends ConsumerStatefulWidget {
  /// Creates the screen.
  const FirmwareUpdateScreen({super.key});

  @override
  ConsumerState<FirmwareUpdateScreen> createState() => _FirmwareUpdateScreenState();
}

class _FirmwareUpdateScreenState extends ConsumerState<FirmwareUpdateScreen> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && ref.read(firmwareUpdateProvider) is FirmwareIdle) {
        unawaited(ref.read(firmwareUpdateProvider.notifier).check());
      }
    });
  }

  Future<void> _confirmInstall(FirmwareRelease release, String running) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        icon: const Icon(Icons.system_update_alt),
        title: Text('Install ${release.version}?'),
        content: const SingleChildScrollView(
          child: Text(
            'This takes about 5 minutes over Bluetooth, or 2 over USB.\n\n'
            'Keep this screen open, the phone near the radio, and the radio powered. '
            'The radio keeps working on the mesh while it receives the update, then restarts.\n\n'
            'Contacts, channels, keys and settings are kept. Messages it is holding for other nodes are lost at the restart.\n\n'
            'If the new firmware does not start properly, the radio goes back to the one it has now.',
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('Install')),
        ],
      ),
    );
    if (ok == true && mounted) unawaited(ref.read(firmwareUpdateProvider.notifier).install(release));
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(firmwareUpdateProvider);
    final info = ref.watch(nodeInfoProvider);
    final ctl = ref.read(firmwareUpdateProvider.notifier);
    final busy = state is FirmwareDownloading || state is FirmwareSending || state is FirmwareRestarting;
    final theme = Theme.of(context);
    final running = info == null ? null : FirmwareName.parse(info.firmware);

    Widget headline(IconData icon, String title, {Color? color}) => Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ExcludeSemantics(child: Icon(icon, color: color ?? GwColors.accentText)),
          const SizedBox(width: 12),
          Expanded(
            child: Semantics(header: true, liveRegion: true, child: Text(title, style: theme.textTheme.titleLarge)),
          ),
        ],
      ),
    );
    Widget progress(double? value, String label) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          label: label,
          value: value == null ? null : '${(value * 100).round()} percent',
          child: LinearProgressIndicator(value: value, minHeight: 8),
        ),
        const SizedBox(height: 8),
        Text(label),
      ],
    );
    String mb(int bytes) => '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

    final List<Widget> body = switch (state) {
      FirmwareIdle() || FirmwareChecking() => [
        headline(Icons.search, 'Looking for updates'),
        progress(null, 'Asking the release server for the newest firmware for this board.'),
      ],
      FirmwareUpToDate(:final running, :final newest) => [
        headline(Icons.check_circle_outline, 'This radio is up to date'),
        Text('It runs $running. The newest release for its board is ${newest.version}.'),
        const SizedBox(height: 16),
        OutlinedButton(onPressed: ctl.check, child: const Text('Check again')),
      ],
      FirmwareAvailable(:final running, :final release) => [
        headline(Icons.system_update_alt, 'Firmware ${release.version} is available'),
        Text('This radio runs $running.'),
        const SizedBox(height: 8),
        Text('Download size: ${mb(release.size)}. The app checks the file before sending it.'),
        const SizedBox(height: 16),
        FilledButton.icon(
          onPressed: () => unawaited(_confirmInstall(release, running)),
          icon: const Icon(Icons.download),
          label: const Text('Download and install'),
        ),
      ],
      FirmwareDownloading(:final got, :final total) => [
        headline(Icons.download, 'Downloading the firmware'),
        progress(total > 0 ? (got / total).clamp(0, 1).toDouble() : null, '${mb(got)} of ${mb(total)}'),
        const SizedBox(height: 16),
        OutlinedButton(onPressed: ctl.cancel, child: const Text('Stop')),
      ],
      FirmwareSending(:final sent, :final total, :final elapsed) => [
        headline(Icons.bluetooth_searching, 'Sending it to the radio'),
        progress(
          total > 0 ? sent / total : null,
          ['${total > 0 ? (sent * 100 ~/ total) : 0}% sent', ?updateTimeLeft(sent, total, elapsed)].join(' · '),
        ),
        const SizedBox(height: 12),
        const Text(
          'Keep this screen open and the phone near the radio. The radio keeps its current firmware until all of it has arrived and been checked.',
        ),
        const SizedBox(height: 16),
        OutlinedButton(onPressed: ctl.cancel, child: const Text('Stop')),
      ],
      FirmwareRestarting(:final release) => [
        headline(Icons.restart_alt, 'The radio is restarting'),
        progress(null, 'It accepted ${release.version}. Waiting for it to reconnect and say which firmware it runs.'),
        const SizedBox(height: 12),
        const Text('Do not unplug it. This can take a minute.'),
      ],
      FirmwareUpdated(:final version) => [
        headline(Icons.check_circle, 'Updated to $version'),
        const Text('The radio restarted and runs the new firmware. Its contacts, channels and settings were kept.'),
        const SizedBox(height: 16),
        FilledButton(onPressed: () => Navigator.maybePop(context), child: const Text('Done')),
      ],
      FirmwareWentBack(:final running, :final release) => [
        headline(Icons.undo, 'The radio went back to $running', color: theme.colorScheme.error),
        Text(
          'It took ${release.version}, but the new firmware did not start properly, so the radio returned to the one it had. '
          'Nothing was lost. You can try again, or update over USB with the web flasher.',
        ),
        const SizedBox(height: 16),
        OutlinedButton(
          onPressed: () {
            ctl.reset();
            unawaited(ctl.check());
          },
          child: const Text('Check again'),
        ),
      ],
      FirmwareUpdateFailed(:final message, :final release, :final afterSend) => [
        headline(
          afterSend ? Icons.hourglass_bottom : Icons.error_outline,
          afterSend ? 'Still waiting for the radio' : 'Not updated',
          color: theme.colorScheme.error,
        ),
        Text(message),
        const SizedBox(height: 16),
        if (release != null && !afterSend && firmwareUpdateBlocker(info) == null)
          FilledButton(
            onPressed: () => unawaited(_confirmInstall(release, running?.version ?? '')),
            child: const Text('Try again'),
          )
        else if (firmwareUpdateBlocker(info) == null)
          OutlinedButton(
            onPressed: () {
              ctl.reset();
              unawaited(ctl.check());
            },
            child: const Text('Check again'),
          ),
      ],
    };

    return PopScope(
      canPop: !busy,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) showSnack(context, 'An update is running. Stop it first, or wait for it to finish.');
      },
      child: Scaffold(
        appBar: AppBar(title: const Text('Update firmware')),
        body: SafeArea(
          child: ReadableWidth(
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                ...body,
                const SizedBox(height: 24),
                if (info != null) Text('Connected radio: ${info.firmware}', style: theme.textTheme.bodySmall),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
