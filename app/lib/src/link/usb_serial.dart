/// USB serial transport for the client link (`docs/CLIENT_PROTOCOL.md` §10):
/// the node's console port, 115200 baud, frames mixed with console text (the
/// frame reader skips the text). Plain Dart: the platform plugins sit behind
/// [SerialPorts] (`usb_serial_platform.dart`), so tests use a fake.
library;

import 'dart:async';

import 'transport.dart';

/// The node's console speed.
const int kUsbBaud = 115200;

/// A serial port the computer or phone can see.
class SerialPortEntry {
  /// Creates an entry.
  const SerialPortEntry(this.name, {this.description = '', this.vendorId, this.productId});

  /// How to open it again: a device path (`/dev/cu.usbserial-0001`), a COM
  /// port (`COM5`), or on Android `vid:pid` in hex.
  final String name;

  /// What the system calls it (`CP2102 USB to UART Bridge Controller`), or empty.
  final String description;

  /// USB vendor ID, if known.
  final int? vendorId;

  /// USB product ID, if known.
  final int? productId;

  /// Whether this is likely a radio board rather than a Bluetooth or modem
  /// port: a USB device, by its IDs or its name.
  bool get looksLikeRadio {
    final d = description.toLowerCase();
    // a phone on a cable (charging, or USB debugging) is not a radio
    if (_phoneVendors.contains(vendorId) || d.contains('android') || d.contains('iphone')) return false;
    if (vendorId != null) return true;
    final n = name.toLowerCase();
    if (n.contains('bluetooth') || n.contains('blth') || n.contains('debug-console')) return false;
    return n.contains('usb') || n.contains('acm') || n.startsWith('com');
  }

  /// USB vendor IDs of phone makers (none of them make a radio board):
  /// Samsung, Google, Apple, Motorola, LG, Huawei, Xiaomi, OnePlus, Sony, HTC.
  static const Set<int> _phoneVendors = {
    0x04e8,
    0x18d1,
    0x05ac,
    0x22b8,
    0x1004,
    0x12d1,
    0x2717,
    0x2a70,
    0x0fce,
    0x0bb4,
  };

  /// What to show: the description, else the port name.
  String get label => description.isNotEmpty ? description : name;
}

/// The device's serial ports.
abstract interface class SerialPorts {
  /// The ports present now.
  Future<List<SerialPortEntry>> list();

  /// Opens [name] at [baud], 8N1, no flow control, with DTR and RTS on (so a
  /// board whose reset hangs off them keeps running). Throws if it can't.
  Future<TransportConnection> open(String name, {int baud = kUsbBaud});
}

/// The user must allow the app to use the USB device (Android asks once).
class UsbPermissionException implements Exception {
  /// Creates the exception.
  const UsbPermissionException();
}

/// A node on a USB cable, as saved: `usb:<port>|<label>`.
class UsbNodeRef {
  /// Creates a reference.
  const UsbNodeRef(this.port, this.label);

  /// Parses [encode] output; null for anything else.
  static UsbNodeRef? tryParse(String text) {
    if (!text.startsWith('usb:')) return null;
    final rest = text.substring(4);
    final bar = rest.indexOf('|');
    if (bar <= 0) return null;
    return UsbNodeRef(rest.substring(0, bar), rest.substring(bar + 1));
  }

  /// The port to open ([SerialPortEntry.name]).
  final String port;

  /// What to call it until the node answers.
  final String label;

  /// The stored form.
  String encode() => 'usb:$port|$label';
}

/// [Transport] over a USB serial port. Each [open] opens the port afresh, so
/// `NodeLink`'s heartbeat and reconnect work as on TCP and Bluetooth.
class UsbTransport implements Transport {
  /// Creates a transport to [node].
  UsbTransport(this.node, this.ports);

  /// The node.
  final UsbNodeRef node;

  /// The device's serial ports.
  final SerialPorts ports;

  @override
  String get label => 'USB ${node.port}';

  /// A cable is physical access, so the link needs no PIN.
  @override
  bool get needsEncryption => false;

  @override
  Future<TransportConnection> open() async {
    try {
      return await ports.open(node.port);
    } on UsbPermissionException {
      throw const TransportFatalException(
        'GhostWave was not allowed to use the USB radio. Unplug it, plug it in again and choose Allow.',
      );
    }
  }
}
