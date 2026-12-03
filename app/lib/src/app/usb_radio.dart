/// [UsbRadio] backed by the `usb_serial` plugin (Android only).
/// Non-Android platforms get a no-op stub so the Dart code compiles everywhere.
library;

import 'dart:async';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:usb_serial/usb_serial.dart';

import '../link/transport.dart';
import '../link/usb.dart';

class _AndroidUsbRadio implements UsbRadio {
  const _AndroidUsbRadio();

  @override
  Future<List<UsbAdvert>> listDevices() async {
    final devices = await UsbSerial.listDevices();
    return [
      for (final d in devices)
        UsbAdvert(d.vid ?? 0, d.pid ?? 0, d.productName ?? 'USB device'),
    ];
  }

  @override
  Future<TransportConnection> connect(int vendorId, int productId) async {
    final devices = await UsbSerial.listDevices();
    UsbDevice? device;
    for (final d in devices) {
      if (d.vid == vendorId && d.pid == productId) {
        device = d;
        break;
      }
    }
    if (device == null) {
      throw const TransportFatalException(
          'USB device not found. Check the cable and try again.');
    }
    UsbPort? port;
    try {
      port = await device.create();
    } on Object {
      throw const TransportFatalException(
          'USB access denied. Tap Allow when prompted, then try again.');
    }
    if (port == null) {
      throw const TransportFatalException('Could not open USB serial port.');
    }
    if (!await port.open()) {
      throw const TransportFatalException('USB serial port did not open.');
    }
    await port.setPortParameters(
        115200, UsbPort.DATABITS_8, UsbPort.STOPBITS_1, UsbPort.PARITY_NONE);
    await port.setDTR(true);
    await port.setRTS(true);
    final stream = port.inputStream;
    if (stream == null) {
      await port.close();
      throw const TransportFatalException('USB input stream not available.');
    }
    return _UsbConnection(port, stream);
  }
}

class _StubUsbRadio implements UsbRadio {
  const _StubUsbRadio();

  @override
  Future<List<UsbAdvert>> listDevices() async => const [];

  @override
  Future<TransportConnection> connect(int vendorId, int productId) async {
    throw const TransportFatalException(
        'USB serial is not supported on this platform.');
  }
}

/// The platform USB radio implementation.
UsbRadio platformUsbRadio() =>
    Platform.isAndroid ? const _AndroidUsbRadio() : const _StubUsbRadio();

class _UsbConnection implements TransportConnection {
  _UsbConnection(this._port, Stream<Uint8List> raw) {
    _sub = raw.listen(
      _ctrl.add,
      onError: (Object _) => _close(),
      onDone: _close,
    );
  }

  final UsbPort _port;
  final _ctrl = StreamController<Uint8List>();
  late final StreamSubscription<Uint8List> _sub;
  bool _closed = false;

  @override
  Stream<Uint8List> get input => _ctrl.stream;

  @override
  void write(List<int> bytes) {
    if (_closed) return;
    unawaited(_port.write(Uint8List.fromList(bytes)).catchError((Object _) => _close()));
  }

  @override
  Future<void> close() async => _close();

  void _close() {
    if (_closed) return;
    _closed = true;
    unawaited(_sub.cancel());
    unawaited(_ctrl.close());
    unawaited(_port.close().catchError((Object _) {}));
  }
}
