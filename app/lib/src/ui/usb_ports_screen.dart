/// Pick a radio plugged in with a USB cable.
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/providers.dart';
import '../app/radios.dart';
import '../link/usb_serial.dart';
import 'theme.dart';
import 'widgets.dart';

/// Lists the serial ports and connects to the one the user taps.
class UsbPortsScreen extends ConsumerStatefulWidget {
  /// Creates the screen.
  const UsbPortsScreen({super.key});

  @override
  ConsumerState<UsbPortsScreen> createState() => _UsbPortsScreenState();
}

class _UsbPortsScreenState extends ConsumerState<UsbPortsScreen> {
  List<SerialPortEntry>? _ports;
  String? _error;
  bool _showAll = false;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    final ports = ref.read(serialPortsProvider);
    if (ports == null) return;
    setState(() => _error = null);
    try {
      final list = await ports.list();
      if (mounted) setState(() => _ports = list);
    } on Object catch (e) {
      if (mounted) setState(() => _error = 'Could not list the USB ports: $e');
    }
  }

  Future<void> _connect(SerialPortEntry p) async {
    final address = UsbNodeRef(p.name, p.label).encode();
    await ref.read(radiosProvider.notifier).switchTo(address);
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final supported = ref.watch(serialPortsProvider) != null;
    final ports = _ports;
    final radios = ports?.where((p) => p.looksLikeRadio).toList() ?? const <SerialPortEntry>[];
    final others = ports?.where((p) => !p.looksLikeRadio).toList() ?? const <SerialPortEntry>[];
    return Scaffold(
      appBar: AppBar(
        title: const Text('USB radios'),
        actions: [
          IconButton(tooltip: 'Look again', icon: const Icon(Icons.refresh), onPressed: supported ? _refresh : null),
        ],
      ),
      body: SafeArea(
        top: false,
        child: ReadableWidth(
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (!supported)
                const SignalPanel(
                  icon: Icons.usb_off,
                  title: 'No USB radios here',
                  detail: 'This device cannot reach a radio over a USB cable. Use Bluetooth instead.',
                )
              else ...[
                const SignalPanel(
                  icon: Icons.usb,
                  title: 'Radio on a USB cable',
                  detail:
                      'Plug the radio in with a data cable, then tap it below. It needs GhostWave firmware '
                      '0.1.0-dev.19 or newer. Close any other program using the port, such as a serial monitor.',
                ),
                const SizedBox(height: GwSpace.lg),
                if (_error != null) Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                if (ports == null)
                  const Center(child: CircularProgressIndicator())
                else if (radios.isEmpty)
                  const ListTile(
                    leading: Icon(Icons.search_off),
                    title: Text('No USB radio found'),
                    subtitle: Text(
                      'Check the cable carries data (some only charge), plug it in again, then tap Look again.',
                    ),
                  ),
                for (final p in radios) _PortTile(port: p, onTap: () => _connect(p)),
                if (others.isNotEmpty) ...[
                  const SizedBox(height: GwSpace.md),
                  SwitchListTile(
                    title: Text('Show other ports (${others.length})'),
                    subtitle: const Text('Ports that do not look like a USB radio'),
                    value: _showAll,
                    onChanged: (v) => setState(() => _showAll = v),
                  ),
                  if (_showAll)
                    for (final p in others) _PortTile(port: p, onTap: () => _connect(p)),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _PortTile extends StatelessWidget {
  const _PortTile({required this.port, required this.onTap});

  final SerialPortEntry port;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ids = port.vendorId == null
        ? null
        : 'USB ${port.vendorId!.toRadixString(16).padLeft(4, '0')}:'
              '${(port.productId ?? 0).toRadixString(16).padLeft(4, '0')}';
    return ListTile(
      leading: const Icon(Icons.usb),
      title: Text(port.label),
      subtitle: Text([if (port.description.isNotEmpty) port.name, ?ids].join(' · '), style: GwText.mono),
      trailing: const Icon(Icons.chevron_right),
      onTap: onTap,
    );
  }
}
