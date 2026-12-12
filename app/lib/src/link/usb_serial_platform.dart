/// The real [SerialPorts]: libserialport on macOS, Windows and Linux, the
/// Android USB host API (`usb_serial`) on Android. Nothing on iOS, which has
/// no USB serial for apps.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_libserialport/flutter_libserialport.dart' as sp;
import 'package:usb_serial/usb_serial.dart' as usb;

import 'transport.dart';
import 'usb_serial.dart';

/// This device's serial ports, or null where the app can't use them.
SerialPorts? platformSerialPorts() {
  if (kIsWeb) return null;
  if (Platform.isAndroid) return const AndroidSerialPorts();
  if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) return const DesktopSerialPorts();
  return null;
}

/// Serial ports through libserialport.
class DesktopSerialPorts implements SerialPorts {
  /// Creates the ports.
  const DesktopSerialPorts();

  @override
  Future<List<SerialPortEntry>> list() async {
    final out = <SerialPortEntry>[];
    for (final name in sp.SerialPort.availablePorts) {
      // macOS lists each port twice: /dev/tty.* waits for carrier detect on
      // open, /dev/cu.* doesn't, so only the cu one is any use
      if (name.startsWith('/dev/tty.')) continue;
      final p = sp.SerialPort(name);
      try {
        final usbPort = p.transport == sp.SerialPortTransport.usb;
        out.add(
          SerialPortEntry(
            name,
            description: p.productName ?? p.description ?? '',
            vendorId: usbPort ? p.vendorId : null,
            productId: usbPort ? p.productId : null,
          ),
        );
      } on Object {
        out.add(SerialPortEntry(name));
      } finally {
        p.dispose();
      }
    }
    return out;
  }

  @override
  Future<TransportConnection> open(String name, {int baud = kUsbBaud}) async {
    final port = sp.SerialPort(name);
    if (!port.openReadWrite()) {
      final why = sp.SerialPort.lastError?.message ?? 'unknown error';
      port.dispose();
      throw Exception('could not open $name: $why');
    }
    final c = sp.SerialPortConfig()
      ..baudRate = baud
      ..bits = 8
      ..parity = sp.SerialPortParity.none
      ..stopBits = 1
      ..setFlowControl(sp.SerialPortFlowControl.none)
      ..dtr = sp.SerialPortDtr.on
      ..rts = sp.SerialPortRts.on;
    try {
      port.config = c;
    } finally {
      c.dispose();
    }
    return _DesktopConnection(port);
  }
}

class _DesktopConnection implements TransportConnection {
  _DesktopConnection(this._port) : _reader = sp.SerialPortReader(_port) {
    _sub = _reader.stream.listen(
      _in.add,
      onError: (Object e) {
        _in.addError(e);
        unawaited(close());
      },
      onDone: () => unawaited(close()),
    );
  }

  final sp.SerialPort _port;
  final sp.SerialPortReader _reader;
  final StreamController<Uint8List> _in = StreamController<Uint8List>();
  late final StreamSubscription<Uint8List> _sub;
  bool _closed = false;

  @override
  Stream<Uint8List> get input => _in.stream;

  @override
  void write(List<int> bytes) {
    if (_closed) return;
    try {
      _port.write(Uint8List.fromList(bytes), timeout: 1000);
    } on Object catch (e) {
      // unplugged: the link is over
      _in.addError(e);
      unawaited(close());
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _sub.cancel();
    _reader.close();
    try {
      _port.close();
    } on Object {
      // already gone
    }
    _port.dispose();
    await _in.close();
  }
}

/// Serial ports through Android's USB host API. A port's name is the
/// device's `vid:pid` in hex, which stays the same across replugs.
class AndroidSerialPorts implements SerialPorts {
  /// Creates the ports.
  const AndroidSerialPorts();

  static String _name(usb.UsbDevice d) =>
      '${(d.vid ?? 0).toRadixString(16).padLeft(4, '0')}:${(d.pid ?? 0).toRadixString(16).padLeft(4, '0')}';

  @override
  Future<List<SerialPortEntry>> list() async {
    final devices = await usb.UsbSerial.listDevices();
    return [
      for (final d in devices)
        SerialPortEntry(
          _name(d),
          description: [d.manufacturerName, d.productName].whereType<String>().where((s) => s.isNotEmpty).join(' '),
          vendorId: d.vid,
          productId: d.pid,
        ),
    ];
  }

  @override
  Future<TransportConnection> open(String name, {int baud = kUsbBaud}) async {
    final devices = await usb.UsbSerial.listDevices();
    usb.UsbDevice? device;
    for (final d in devices) {
      if (_name(d) == name) device = d;
    }
    if (device == null) throw Exception('the USB radio is not plugged in');
    // asks the user the first time; null if they refuse
    final port = await device.create();
    if (port == null) throw const UsbPermissionException();
    if (!await port.open()) throw Exception('could not open the USB radio');
    await port.setDTR(true);
    await port.setRTS(true);
    await port.setPortParameters(baud, usb.UsbPort.DATABITS_8, usb.UsbPort.STOPBITS_1, usb.UsbPort.PARITY_NONE);
    final input = port.inputStream;
    if (input == null) {
      await port.close();
      throw Exception('the USB radio gave no input stream');
    }
    return _AndroidConnection(port, input);
  }
}

class _AndroidConnection implements TransportConnection {
  _AndroidConnection(this._port, Stream<Uint8List> input) {
    _sub = input.listen(
      _in.add,
      onError: (Object e) {
        _in.addError(e);
        unawaited(close());
      },
      onDone: () => unawaited(close()),
    );
  }

  final usb.UsbPort _port;
  final StreamController<Uint8List> _in = StreamController<Uint8List>();
  late final StreamSubscription<Uint8List> _sub;
  bool _closed = false;

  @override
  Stream<Uint8List> get input => _in.stream;

  @override
  void write(List<int> bytes) {
    if (_closed) return;
    unawaited(
      _port.write(Uint8List.fromList(bytes)).catchError((Object e) {
        _in.addError(e);
        unawaited(close());
      }),
    );
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _sub.cancel();
    try {
      await _port.close();
    } on Object {
      // already gone
    }
    await _in.close();
  }
}
