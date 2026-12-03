/// USB serial transport for the client link.
library;

import 'dart:typed_data';

import 'transport.dart';

/// A USB serial device attached to the phone.
class UsbAdvert {
  /// Creates a sighting.
  const UsbAdvert(this.vendorId, this.productId, this.name);

  /// USB vendor ID.
  final int vendorId;

  /// USB product ID.
  final int productId;

  /// Human-readable device name.
  final String name;
}

/// Phone-to-node connection over a USB serial cable.
abstract interface class UsbRadio {
  /// USB serial devices currently attached to the phone's host port.
  Future<List<UsbAdvert>> listDevices();

  /// Opens a serial link to the device identified by [vendorId]:[productId].
  Future<TransportConnection> connect(int vendorId, int productId);
}

/// A remembered USB serial node. Stored as `usb:<vid>:<pid>:<name>`,
/// next to `ble:<id>|<name>` and `host:port`.
class UsbNodeRef {
  /// Creates a reference.
  const UsbNodeRef(this.vendorId, this.productId, this.name);

  /// Parses [encode] output; null for anything else.
  static UsbNodeRef? tryParse(String text) {
    if (!text.startsWith('usb:')) return null;
    final rest = text.substring(4);
    final first = rest.indexOf(':');
    if (first < 0) return null;
    final second = rest.indexOf(':', first + 1);
    if (second < 0) return null;
    final vid = int.tryParse(rest.substring(0, first));
    final pid = int.tryParse(rest.substring(first + 1, second));
    if (vid == null || pid == null) return null;
    return UsbNodeRef(vid, pid, rest.substring(second + 1));
  }

  /// USB vendor ID.
  final int vendorId;

  /// USB product ID.
  final int productId;

  /// Display name.
  final String name;

  /// The stored form.
  String encode() => 'usb:$vendorId:$productId:$name';
}

/// [Transport] over USB serial. Each [open] is a fresh serial connection.
class UsbTransport implements Transport {
  /// Creates a transport to [node].
  const UsbTransport(this.node, this.radio);

  /// The node.
  final UsbNodeRef node;

  /// The phone's USB.
  final UsbRadio radio;

  @override
  String get label => node.name;

  // physical cable — no network encryption needed
  @override
  bool get needsEncryption => false;

  @override
  Future<TransportConnection> open() => radio.connect(node.vendorId, node.productId);
}
