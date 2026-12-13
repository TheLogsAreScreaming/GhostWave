import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/providers.dart';
import '../app/radios.dart';
import '../link/ble.dart';
import '../link/contact_card.dart';
import '../link/node_link.dart';
import '../link/transport.dart';
import '../link/usb_serial.dart';
import 'ble_scan_screen.dart';
import 'connection_health.dart';
import 'format.dart';
import 'my_radios_screen.dart';
import 'theme.dart';
import 'usb_ports_screen.dart';
import 'widgets.dart';

/// Enter the node's `host:port`, connect, see the link state.
class ConnectScreen extends ConsumerStatefulWidget {
  /// Creates the screen.
  const ConnectScreen({super.key});

  @override
  ConsumerState<ConnectScreen> createState() => _ConnectScreenState();
}

class _ConnectScreenState extends ConsumerState<ConnectScreen> {
  late final TextEditingController _address;
  String? _error;

  @override
  void initState() {
    super.initState();
    final saved = ref.read(nodeAddressProvider);
    _address = TextEditingController(text: saved == null || TcpAddress.tryParse(saved) == null ? '' : saved);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (ref.read(nodeLinkProvider).state case final LinkNeedsPin s) unawaited(askForPin(context, ref, s));
    });
  }

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  Future<void> _pasteAddress() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if (!mounted) return;
      final address = data?.text?.trim() ?? '';
      if (TcpAddress.tryParse(address) == null) {
        setState(() => _error = 'Copy a node address in host:port format first.');
        return;
      }
      _address.text = address;
      setState(() => _error = null);
    } on PlatformException {
      if (mounted) setState(() => _error = 'Could not read the clipboard.');
    }
  }

  Future<void> _connect() async {
    final saved = ref.read(nodeAddressProvider);
    if (_address.text.trim().isEmpty && saved != null && TcpAddress.tryParse(saved) == null) {
      setState(() => _error = null);
      await ref.read(nodeAddressProvider.notifier).connectAddress(saved);
      return;
    }
    final a = TcpAddress.tryParse(_address.text);
    if (a == null) {
      setState(() => _error = 'Use host:port, e.g. 192.168.1.20:47800');
      return;
    }
    setState(() => _error = null);
    FocusScope.of(context).unfocus();
    if (a.toString() != ref.read(nodeAddressProvider)) {
      await ref.read(radiosProvider.notifier).switchTo(a.toString()); // another radio: let go of this one first
      return;
    }
    await ref.read(nodeAddressProvider.notifier).connectTo(a);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(linkStateProvider, (_, next) {
      if (next.value case final LinkNeedsPin s) unawaited(askForPin(context, ref, s));
    });
    final state = ref.watch(linkStateProvider).value ?? const LinkIdle();
    final active = state is! LinkIdle && state is! LinkFailed && state is! LinkNeedsPin;
    return Scaffold(
      appBar: AppBar(title: const Text('Connect to a node')),
      body: SafeArea(
        top: false,
        child: ReadableWidth(
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              const SignalPanel(
                icon: Icons.settings_input_antenna,
                title: 'Connect your radio',
                detail: 'Find a nearby Bluetooth radio, use a USB cable, or enter a network address.',
              ),
              const SizedBox(height: GwSpace.lg),
              FilledButton.icon(
                onPressed: () =>
                    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const BleScanScreen())),
                icon: const Icon(Icons.bluetooth_searching),
                label: const Text('Find Bluetooth nodes'),
              ),
              if (ref.watch(serialPortsProvider) != null) ...[
                const SizedBox(height: GwSpace.sm),
                OutlinedButton.icon(
                  onPressed: () =>
                      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const UsbPortsScreen())),
                  icon: const Icon(Icons.usb),
                  label: const Text('Connect with a USB cable'),
                ),
              ],
              const SectionLabel('Network address'),
              TextField(
                controller: _address,
                keyboardType: TextInputType.url,
                autocorrect: false,
                decoration: InputDecoration(
                  labelText: 'Node address (host:port)',
                  hintText: '192.168.1.20:47800',
                  errorText: _error,
                  prefixIcon: const Icon(Icons.lan_outlined),
                  suffixIcon: IconButton(
                    tooltip: 'Paste node address',
                    icon: const Icon(Icons.content_paste),
                    onPressed: _pasteAddress,
                  ),
                ),
                onSubmitted: (_) => _connect(),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _connect,
                      icon: const Icon(Icons.link),
                      label: Text(active ? 'Reconnect' : 'Connect'),
                    ),
                  ),
                  if (active) ...[
                    const SizedBox(width: 12),
                    OutlinedButton.icon(
                      onPressed: () => ref.read(nodeAddressProvider.notifier).disconnect(),
                      icon: const Icon(Icons.link_off),
                      label: const Text('Disconnect'),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 8),
              const SizedBox(height: GwSpace.xs),
              const SizedBox(height: 24),
              LinkStateCard(state: state),
              if (state is LinkUp) const ConnectionHealthCard(),
              if (state is LinkWaiting || state is LinkFailed)
                TroubleshootCard(
                  state: state,
                  bluetooth: BleNodeRef.tryParse(ref.watch(nodeAddressProvider) ?? '') != null,
                ),
              const MyRadiosSection(),
              _RecentNodes(
                current: ref.watch(nodeAddressProvider),
                onConnect: (address) {
                  if (TcpAddress.tryParse(address) != null && BleNodeRef.tryParse(address) == null) {
                    _address.text = address;
                  }
                  setState(() => _error = null);
                  unawaited(ref.read(radiosProvider.notifier).switchTo(address));
                },
              ),
              const SizedBox(height: 24),
              const ExpansionTile(
                leading: Icon(Icons.help_outline),
                title: Text('Network setup help'),
                children: [_Help()],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A card describing [state].
class LinkStateCard extends ConsumerWidget {
  /// Creates the card.
  const LinkStateCard({required this.state, super.key});

  /// The state to show.
  final LinkState state;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final saved = ref.watch(nodeAddressProvider);
    final bluetooth = saved != null && BleNodeRef.tryParse(saved) != null;
    final radio = ref.watch(activeRadioProvider)?.displayName;
    final scheme = Theme.of(context).colorScheme;
    final (IconData icon, Color color, String title, String detail) = switch (state) {
      LinkIdle() => (Icons.link_off, scheme.outline, 'Not connected', 'Enter the node address above.'),
      LinkConnecting(:final target, :final attempt) => (
        Icons.sync,
        scheme.tertiary,
        'Connecting…',
        attempt > 1 ? '${radio ?? target} (attempt $attempt)' : radio ?? target,
      ),
      LinkUp(:final target, :final info) => (
        Icons.check_circle,
        GwColors.success,
        'Connected to ${radio ?? decodeLenient(info.name)}',
        '$target · node ${nodeIdHex(info.nodeId)} · ${info.firmware}',
      ),
      LinkWaiting(:final target, :final reason, probing: true) => (
        Icons.bluetooth_searching,
        scheme.tertiary,
        'Looking for the radio',
        '$target: $reason. It connects as soon as it is seen.',
      ),
      LinkWaiting(:final target, :final reason, :final retryIn) => (
        Icons.schedule,
        scheme.tertiary,
        'Reconnecting in ${retryIn.inSeconds} s',
        '$target: $reason',
      ),
      LinkNeedsPin(:final target, :final wrong) => (
        Icons.lock_outline,
        scheme.error,
        wrong ? 'Wrong PIN' : 'PIN needed',
        '$target asks for the PIN it printed when it started.',
      ),
      LinkNeedsRepair(:final target, :final reason) => (
        Icons.bluetooth_disabled,
        scheme.error,
        'Pair again',
        '$target: $reason',
      ),
      LinkFailed(:final target, :final reason) => (Icons.error, scheme.error, 'Stopped', '$target: $reason'),
    };
    return Card(
      child: ListTile(
        leading: Icon(icon, color: color, size: 32),
        title: Text(title),
        subtitle: Text(
          '$detail\n${switch (state) {
            LinkUp() => 'Live details below.',
            LinkWaiting() when !bluetooth => 'Check Wi-Fi and the node address. Reconnection is automatic.',
            LinkFailed() when !bluetooth => 'Check the host and port, then retry on the same network.',
            LinkNeedsPin() => 'Use the PIN printed by the node at startup.',
            LinkNeedsRepair() => 'Forget the radio in the phone\'s Bluetooth settings, then tap Pair again.',
            LinkWaiting() => 'Keep the radio nearby and Bluetooth enabled. Reconnection is automatic.',
            LinkFailed() => 'Check Nearby devices permission and the pairing code. If the radio pairing was cleared, forget it in Android Bluetooth settings and pair again.',
            _ => 'For Bluetooth, power the radio and disconnect any other phone using it.',
          }}',
        ),
        trailing: switch (state) {
          LinkNeedsPin() => TextButton(
            onPressed: () => unawaited(askForPin(context, ref, state as LinkNeedsPin)),
            child: const Text('Enter PIN'),
          ),
          LinkNeedsRepair() => TextButton(
            onPressed: () => ref.read(nodeLinkProvider).retryNow(),
            child: const Text('Pair again'),
          ),
          LinkWaiting() || LinkFailed() => TextButton(
            onPressed: () => ref.read(nodeLinkProvider).retryNow(),
            child: const Text('Retry now'),
          ),
          _ => null,
        },
      ),
    );
  }
}

/// One-tap reconnect to nodes used before.
class _RecentNodes extends ConsumerWidget {
  const _RecentNodes({required this.current, required this.onConnect});

  /// The saved address (the one the link is using or will use).
  final String? current;

  /// Connects to an address.
  final void Function(String address) onConnect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // radios that answered are under My radios; these are addresses that never did
    final radios = {for (final r in ref.watch(radiosProvider)) r.address};
    final recent = [
      for (final r in ref.watch(recentNodesProvider))
        if (!radios.contains(r.address)) r,
    ];
    if (recent.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionLabel('Recent nodes'),
          for (final r in recent)
            ListTile(
              leading: Icon(
                r.address == current
                    ? Icons.radio_button_checked
                    : BleNodeRef.tryParse(r.address) != null
                    ? Icons.bluetooth
                    : UsbNodeRef.tryParse(r.address) != null
                    ? Icons.usb
                    : Icons.history,
              ),
              title: Text(r.label),
              subtitle: Text(
                [
                  if (BleNodeRef.tryParse(r.address) != null)
                    'Bluetooth'
                  else if (UsbNodeRef.tryParse(r.address) case final u?)
                    'USB ${u.port}'
                  else if (r.nodeId != null)
                    r.address,
                  'used ${timeAgo(r.lastUsed)}',
                ].join(' · '),
                style: GwText.mono.copyWith(fontSize: 12),
              ),
              onTap: () => onConnect(r.address),
              trailing: IconButton(
                tooltip: 'Forget ${r.label}',
                icon: const Icon(Icons.close),
                onPressed: () => ref.read(recentNodesProvider.notifier).remove(r.address),
              ),
            ),
        ],
      ),
    );
  }
}

class _Help extends StatelessWidget {
  const _Help();

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.bodySmall;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(GwSpace.lg),
        child: Text(
          'Testing without radios: on a computer on the same Wi-Fi, run\n'
          '  firmware/pi/tools/vmesh_lan.sh -n 4 --lan\n'
          'from the GhostWave repo. It prints one address per virtual node '
          '(ports 47800 and up). Enter one here.\n\n'
          'On a network the node asks for a PIN, which it prints at start. The PIN keeps others '
          'from driving your node, and the link is encrypted with keys agreed from it.',
          style: style,
        ),
      ),
    );
  }
}
