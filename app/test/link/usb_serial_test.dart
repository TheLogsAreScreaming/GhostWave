// The USB serial transport against a fake port: the saved form, which ports
// look like radios, a session through console text on the same port, unplug
// and replug, and a refused USB permission.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/link/node_link.dart';
import 'package:ghostwave_app/src/link/transport.dart';
import 'package:ghostwave_app/src/link/usb_serial.dart';

import 'fake_node.dart';

/// A fake node's connection with console log lines mixed into what it sends,
/// as the real port carries both.
class NoisyConnection implements TransportConnection {
  NoisyConnection(this.inner) {
    _sub = inner.input.listen((chunk) {
      _in.add(Uint8List.fromList(utf8.encode('rx 1 tx 2 (log line)\n')));
      _in.add(chunk);
    }, onDone: () => unawaited(_in.close()));
  }

  final TransportConnection inner;
  final StreamController<Uint8List> _in = StreamController<Uint8List>();
  late final StreamSubscription<Uint8List> _sub;

  @override
  Stream<Uint8List> get input => _in.stream;

  @override
  void write(List<int> bytes) => inner.write(bytes);

  @override
  Future<void> close() async {
    await _sub.cancel();
    await inner.close();
    if (!_in.isClosed) await _in.close();
  }
}

class FakePorts implements SerialPorts {
  FakePorts(this.node);

  final FakeNode node;
  bool plugged = true;
  bool denied = false;
  final List<String> opened = <String>[];

  @override
  Future<List<SerialPortEntry>> list() async => [
    if (plugged)
      const SerialPortEntry('/dev/cu.usbserial-0001', description: 'CP2102', vendorId: 0x10c4, productId: 0xea60),
    const SerialPortEntry('/dev/cu.Bluetooth-Incoming-Port'),
  ];

  @override
  Future<TransportConnection> open(String name, {int baud = kUsbBaud}) async {
    opened.add(name);
    if (denied) throw const UsbPermissionException();
    if (!plugged) throw Exception('the USB radio is not plugged in');
    return NoisyConnection(await node.open());
  }
}

void main() {
  test('stored form', () {
    const r = UsbNodeRef('/dev/cu.usbserial-0001', 'CP2102');
    expect(r.encode(), 'usb:/dev/cu.usbserial-0001|CP2102');
    final back = UsbNodeRef.tryParse(r.encode())!;
    expect((back.port, back.label), ('/dev/cu.usbserial-0001', 'CP2102'));
    expect(UsbNodeRef.tryParse('usb:10c4:ea60|Silicon Labs CP2102')!.port, '10c4:ea60');
    expect(UsbNodeRef.tryParse('ble:AA|GhostWave-1'), isNull);
    expect(UsbNodeRef.tryParse('usb:|x'), isNull);
    expect(UsbNodeRef.tryParse('192.168.1.2:4403'), isNull);
    // a USB address is never taken for a network one
    expect(TcpAddress.tryParse(r.encode()), isNull);
    expect(TcpAddress.tryParse('usb:COM5|USB Serial'), isNull);
    expect(TcpAddress.tryParse('usb:10c4:ea60|CP2102'), isNull);
  });

  test('which ports look like a radio', () {
    expect(const SerialPortEntry('/dev/cu.usbserial-0001').looksLikeRadio, isTrue);
    expect(const SerialPortEntry('/dev/cu.usbmodem14101').looksLikeRadio, isTrue);
    expect(const SerialPortEntry('/dev/ttyACM0').looksLikeRadio, isTrue);
    expect(const SerialPortEntry('/dev/ttyUSB0').looksLikeRadio, isTrue);
    expect(const SerialPortEntry('COM5').looksLikeRadio, isTrue);
    expect(const SerialPortEntry('anything', vendorId: 0x239a).looksLikeRadio, isTrue);
    expect(const SerialPortEntry('/dev/cu.Bluetooth-Incoming-Port').looksLikeRadio, isFalse);
    expect(const SerialPortEntry('/dev/cu.BLTH').looksLikeRadio, isFalse);
    expect(const SerialPortEntry('/dev/cu.debug-console').looksLikeRadio, isFalse);
    // phones on a cable: by vendor ID, or by name when the ID is unknown
    expect(
      const SerialPortEntry(
        '/dev/cu.usbmodemR5X0000002',
        description: 'SAMSUNG_Android',
        vendorId: 0x04e8,
        productId: 0x6860,
      ).looksLikeRadio,
      isFalse,
    );
    expect(const SerialPortEntry('18d1:4ee7', vendorId: 0x18d1).looksLikeRadio, isFalse);
    expect(const SerialPortEntry('/dev/cu.usbmodem1', description: 'Pixel Android').looksLikeRadio, isFalse);
    expect(const SerialPortEntry('/dev/cu.usbmodem2', description: 'iPhone').looksLikeRadio, isFalse);
    // radio boards are still radios
    expect(
      const SerialPortEntry(
        '/dev/cu.usbmodem1434101',
        description: 'WisCore RAK4631 Board',
        vendorId: 0x239a,
      ).looksLikeRadio,
      isTrue,
    );
    expect(const SerialPortEntry('10c4:ea60', vendorId: 0x10c4).looksLikeRadio, isTrue);
    expect(const SerialPortEntry('/dev/cu.x', description: 'CP2102').label, 'CP2102');
    expect(const SerialPortEntry('/dev/cu.x').label, '/dev/cu.x');
  });

  test('no PIN on a cable', () {
    final t = UsbTransport(const UsbNodeRef('COM5', 'x'), FakePorts(FakeNode()));
    expect(t.needsEncryption, isFalse);
    expect(t.label, 'USB COM5');
  });

  test('connects through console text, survives unplug and replug', () {
    fakeAsync((fa) {
      final node = FakeNode();
      final ports = FakePorts(node);
      final link = NodeLink();
      link.connect(UsbTransport(const UsbNodeRef('/dev/cu.usbserial-0001', 'CP2102'), ports));
      fa.flushMicrotasks();
      expect(link.state, isA<LinkUp>());
      expect(ports.opened, ['/dev/cu.usbserial-0001']);

      ports.plugged = false;
      unawaited(node.last.drop());
      fa.flushMicrotasks();
      expect(link.state, isA<LinkWaiting>());
      fa.elapse(const Duration(seconds: 10));
      expect(link.state, isNot(isA<LinkUp>()));

      ports.plugged = true;
      fa.elapse(const Duration(seconds: 21));
      expect(link.state, isA<LinkUp>());
      expect(node.requests.where((r) => r.hasHello()), hasLength(2));
      link.dispose();
      fa.flushTimers(flushPeriodicTimers: false);
    });
  });

  test('a refused USB permission stops with what to do', () {
    fakeAsync((fa) {
      final ports = FakePorts(FakeNode())..denied = true;
      final link = NodeLink();
      link.connect(UsbTransport(const UsbNodeRef('10c4:ea60', 'CP2102'), ports));
      fa.flushMicrotasks();
      expect(link.state, isA<LinkFailed>());
      expect((link.state as LinkFailed).reason, contains('Allow'));
      fa.elapse(const Duration(minutes: 2));
      expect(ports.opened, hasLength(1));
      link.dispose();
      fa.flushTimers(flushPeriodicTimers: false);
    });
  });
}
