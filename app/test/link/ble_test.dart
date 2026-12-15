// The Bluetooth transport against a fake radio: MTU sizes, fragmentation both
// ways, pairing failure, Bluetooth off, drop and reconnect.
import 'dart:async';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/gen/ghostwave.pb.dart' as pb;
import 'package:ghostwave_app/src/link/ble.dart';
import 'package:ghostwave_app/src/link/frame_codec.dart';
import 'package:ghostwave_app/src/link/node_link.dart';

/// A node at the far end of a fake GATT link.
class FakeLink implements BleLink {
  FakeLink(this.radio);

  final FakeRadio radio;
  final StreamController<Uint8List> _notes = StreamController<Uint8List>.broadcast(sync: true);
  final Completer<void> _gone = Completer<void>();
  final List<int> writeSizes = <int>[];
  final FrameReader _reader = FrameReader();
  bool subscribed = false;
  bool closed = false;
  bool silent = false;

  @override
  Future<int> negotiateMtu(int want) async {
    if (radio.mtu == null) throw StateError('no MTU exchange');
    return radio.mtu!;
  }

  @override
  Stream<Uint8List> get notifications => _notes.stream;

  @override
  Future<void> subscribe() async {
    if (radio.pairingFails) throw const BleAuthException();
    if (radio.staleBond) throw const BleStaleBondException();
    subscribed = true;
  }

  @override
  Future<void> write(Uint8List bytes) async {
    if (radio.failWrites) throw StateError('write failed');
    writeSizes.add(bytes.length);
    _reader.push(bytes);
    for (final e in _reader.drain()) {
      if (e is Frame) _request(pb.ToRadio.fromBuffer(e.body));
    }
  }

  void _request(pb.ToRadio r) {
    radio.requests.add(r);
    if (r.hasHello()) {
      notifyFrame(
        pb.FromRadio(
          reqId: r.reqId,
          nodeInfo: pb.NodeInfo(protocolVersion: 1, nodeId: 7, firmware: 'ghostwave-rak4631', maxTextBytes: 73),
        ),
      );
    } else if (r.hasGetStatus()) {
      notifyFrame(pb.FromRadio(reqId: r.reqId, status: pb.Status()));
    }
  }

  /// Sends a frame in notifications of at most MTU - 3 bytes.
  void notifyFrame(pb.FromRadio m) {
    if (silent) return;
    final f = encodeFrame(m.writeToBuffer());
    final chunk = (radio.mtu ?? kBleMinMtu) - 3;
    scheduleMicrotask(() {
      for (var off = 0; off < f.length; off += chunk) {
        _notes.add(Uint8List.fromList(f.sublist(off, (off + chunk).clamp(0, f.length))));
      }
    });
  }

  void drop() {
    if (!_gone.isCompleted) _gone.complete();
  }

  @override
  Future<void> get disconnected => _gone.future;

  @override
  Future<int> readRssi() async => radio.linkRssi;

  @override
  Future<void> close() async {
    closed = true;
    drop();
  }
}

class FakeRadio implements BleRadio {
  int linkRssi = -67;
  int? mtu = 247;
  bool pairingFails = false;
  bool staleBond = false;
  bool failWrites = false;
  bool connectFails = false;

  /// The node advertises (is not connected to another phone, is in range).
  bool advertising = true;
  int scans = 0;
  int connects = 0;
  BleAvailability state = BleAvailability.on;
  final List<FakeLink> links = <FakeLink>[];
  final List<pb.ToRadio> requests = <pb.ToRadio>[];

  @override
  Future<BleAvailability> availability() async => state;

  @override
  Future<void> ensurePermissions() async {}

  @override
  Stream<BleAdvert> scan() {
    scans++;
    // like a real scan: sightings while it runs, never done on its own
    late final StreamController<BleAdvert> c;
    c = StreamController<BleAdvert>(
      onListen: () {
        if (advertising) scheduleMicrotask(() => c.add(const BleAdvert('AA:BB', 'GhostWave-a11b', -60)));
      },
    );
    return c.stream;
  }

  @override
  Future<BleLink> connect(String id) async {
    connects++;
    if (connectFails) throw StateError('out of range');
    final l = FakeLink(this);
    links.add(l);
    return l;
  }
}

const BleNodeRef node = BleNodeRef('AA:BB', 'GhostWave-a11b');

void main() {
  test('stored form', () {
    final back = BleNodeRef.tryParse(node.encode())!;
    expect([back.id, back.name], ['AA:BB', 'GhostWave-a11b']);
    expect(BleNodeRef.tryParse('192.168.1.20:47800'), isNull);
    expect(BleNodeRef.tryParse('ble:noname'), isNull);
  });

  void connectAt(int? mtu, void Function(FakeRadio, NodeLink, FakeAsync) body) {
    fakeAsync((fa) {
      final radio = FakeRadio()..mtu = mtu;
      final link = NodeLink();
      link.connect(BleTransport(node, radio));
      fa.flushMicrotasks();
      body(radio, link, fa);
      link.dispose();
      fa.flushTimers(flushPeriodicTimers: false);
    });
  }

  test('the phone-to-radio Bluetooth signal is readable on a Bluetooth link; bad readings are null', () {
    connectAt(185, (radio, link, fa) {
      final s = (link.state as LinkUp).session;
      expect(s.canReadLinkSignal, isTrue);
      int? got;
      unawaited(s.readLinkSignalDbm().then((v) => got = v));
      fa.flushMicrotasks();
      expect(got, -67);
      radio.linkRssi = 0; // some phones report 0 for "no reading"
      unawaited(s.readLinkSignalDbm().then((v) => got = v));
      fa.flushMicrotasks();
      expect(got, isNull);
      fa.elapse(const Duration(seconds: 16)); // a heartbeat round trip is measured
      expect(link.lastRoundTrip, isNotNull);
    });
  });

  for (final (mtu, largest) in [(23, 20), (185, 182), (247, 244), (517, 244), (null, 20)]) {
    test('MTU $mtu: writes of at most $largest bytes, and Hello gets through', () {
      connectAt(mtu, (radio, link, fa) {
        expect(link.state, isA<LinkUp>());
        expect(radio.links.single.subscribed, isTrue);
        final big = pb.ToRadio(sendText: pb.SendText(dest: 1, text: List.filled(150, 0x41)));
        unawaited((link.state as LinkUp).session.request(big).catchError((Object _) => pb.FromRadio()));
        fa.flushMicrotasks();
        expect(radio.requests.last.sendText.text, hasLength(150), reason: 'reassembled in order');
        final sizes = radio.links.single.writeSizes;
        expect(sizes.reduce((a, b) => a > b ? a : b), lessThanOrEqualTo(largest));
        if (mtu == 23) expect(sizes.where((s) => s == 20).length, greaterThan(5));
        fa.elapse(const Duration(seconds: 9)); // the unanswered request times out
      });
    });
  }

  test('fragmented notifications are reassembled (MTU 23)', () {
    connectAt(23, (radio, link, fa) {
      final events = <pb.FromRadio>[];
      link.events.listen(events.add);
      radio.links.single.notifyFrame(pb.FromRadio(text: pb.TextMessage(src: 9, msgId: 1, text: List.filled(70, 0x42))));
      fa.flushMicrotasks();
      expect(events.single.text.text, hasLength(70));
    });
  });

  test('a drop reconnects without user action, and Hello runs again', () {
    connectAt(247, (radio, link, fa) {
      radio.links.single.drop();
      fa.flushMicrotasks();
      expect(link.state, isA<LinkWaiting>());
      fa.elapse(const Duration(seconds: 1));
      expect(link.state, isA<LinkUp>());
      expect(radio.links, hasLength(2));
      expect(radio.requests.where((r) => r.hasHello()), hasLength(2));
    });
  });

  test('out of range keeps retrying, then recovers', () {
    fakeAsync((fa) {
      final radio = FakeRadio()..connectFails = true;
      final link = NodeLink();
      link.connect(BleTransport(node, radio));
      fa.flushMicrotasks();
      expect(link.state, isA<LinkWaiting>());
      fa.elapse(const Duration(seconds: 30));
      radio.connectFails = false;
      fa.elapse(const Duration(seconds: 21));
      expect(link.state, isA<LinkUp>());
      link.dispose();
      fa.flushTimers(flushPeriodicTimers: false);
    });
  });

  test('a link that goes silent is caught by the heartbeat', () {
    connectAt(247, (radio, link, fa) {
      radio.links.single.silent = true;
      fa.elapse(const Duration(seconds: 27));
      expect(radio.links.length, greaterThanOrEqualTo(2));
    });
  });

  test('a failed write ends the connection and it reconnects', () {
    connectAt(247, (radio, link, fa) {
      radio.failWrites = true;
      unawaited(
        (link.state as LinkUp).session
            .request(pb.ToRadio(getStatus: pb.GetStatus()))
            .catchError((Object _) => pb.FromRadio()),
      );
      fa.flushMicrotasks();
      expect(radio.links.single.closed, isTrue);
      radio.failWrites = false;
      fa.elapse(const Duration(seconds: 1));
      expect(link.state, isA<LinkUp>());
    });
  });

  test('failed pairing stops, with what to do; no passkey dialog loop', () {
    fakeAsync((fa) {
      final radio = FakeRadio()..pairingFails = true;
      final link = NodeLink();
      link.connect(BleTransport(node, radio));
      fa.flushMicrotasks();
      expect(link.state, isA<LinkNeedsRepair>(), reason: 'a lost or refused bond is terminal: pair again');
      expect((link.state as LinkFailed).reason, contains('passkey'));
      expect(radio.links.single.closed, isTrue);
      fa.elapse(const Duration(minutes: 2));
      expect(radio.links, hasLength(1));
      radio.pairingFails = false;
      link.retryNow();
      fa.flushMicrotasks();
      expect(link.state, isA<LinkUp>());
      link.dispose();
      fa.flushTimers(flushPeriodicTimers: false);
    });
  });

  test('an old pairing from earlier firmware stops with how to fix it', () {
    fakeAsync((fa) {
      final radio = FakeRadio()..staleBond = true;
      final link = NodeLink();
      link.connect(BleTransport(node, radio));
      fa.flushMicrotasks();
      expect(link.state, isA<LinkNeedsRepair>());
      expect((link.state as LinkFailed).reason, allOf(contains('forget'), contains('passkey the node shows')));
      fa.elapse(const Duration(minutes: 2));
      expect(radio.links, hasLength(1)); // no retry loop
      link.dispose();
      fa.flushTimers(flushPeriodicTimers: false);
    });
  });

  test('Bluetooth off waits and recovers; no permission stops', () {
    fakeAsync((fa) {
      final radio = FakeRadio()..state = BleAvailability.off;
      final link = NodeLink();
      link.connect(BleTransport(node, radio));
      fa.flushMicrotasks();
      expect((link.state as LinkWaiting).reason, contains('Bluetooth is off'));
      radio.state = BleAvailability.on;
      fa.elapse(const Duration(seconds: 3));
      expect(link.state, isA<LinkUp>());
      link.disconnect();
      radio.state = BleAvailability.unauthorized;
      link.connect(BleTransport(node, radio));
      fa.flushMicrotasks();
      expect((link.state as LinkFailed).reason, contains('Nearby devices'));
      link.dispose();
      fa.flushTimers(flushPeriodicTimers: false);
    });
  });

  test('each reconnect scans first; a node not advertising is not connected to', () {
    fakeAsync((fa) {
      final radio = FakeRadio()..advertising = false;
      final link = NodeLink();
      link.connect(BleTransport(node, radio));
      fa.flushMicrotasks();
      fa.elapse(kBleScanWindow);
      expect(link.state, isA<LinkWaiting>());
      expect((link.state as LinkWaiting).reason, contains('not seen nearby'));
      expect(radio.connects, 0, reason: 'no connect to a node that is not seen');
      radio.advertising = true;
      fa.elapse(const Duration(seconds: 2)); // the second try comes 2 s after a failed first
      expect(link.state, isA<LinkUp>());
      expect(radio.connects, 1);
      link.dispose();
      fa.flushTimers(flushPeriodicTimers: false);
    });
  });

  test('after 5 failures in a row it only scans until the node is seen, then connects', () {
    fakeAsync((fa) {
      final radio = FakeRadio()..connectFails = true;
      final link = NodeLink();
      link.connect(BleTransport(node, radio));
      fa.flushMicrotasks();
      // 2 + 5 + 10 + 20 s of backoff: attempts 1..5 all fail at connect
      fa.elapse(const Duration(seconds: 38));
      expect(radio.connects, 5);
      expect((link.state as LinkWaiting).probing, isTrue);
      radio.advertising = false;
      fa.elapse(const Duration(seconds: 100));
      expect(radio.connects, 5, reason: 'scan-only probes while it is not seen');
      expect((link.state as LinkWaiting).probing, isTrue);
      expect((link.state as LinkWaiting).reason, contains('looking for it'));
      final scansBefore = radio.scans;
      radio
        ..advertising = true
        ..connectFails = false;
      fa.elapse(const Duration(seconds: 21));
      expect(link.state, isA<LinkUp>());
      expect(radio.connects, 6);
      expect(radio.scans, scansBefore + 1, reason: 'the probe sighting is fresh: no second scan before the connect');
      link.dispose();
      fa.flushTimers(flushPeriodicTimers: false);
    });
  });

  test('Retry now after probing goes straight back to a full attempt', () {
    fakeAsync((fa) {
      final radio = FakeRadio()..connectFails = true;
      final link = NodeLink(probeAfterFailures: 1);
      link.connect(BleTransport(node, radio));
      fa.flushMicrotasks();
      expect((link.state as LinkWaiting).probing, isTrue);
      radio.connectFails = false;
      link.retryNow();
      fa.flushMicrotasks();
      expect(link.state, isA<LinkUp>());
      link.dispose();
      fa.flushTimers(flushPeriodicTimers: false);
    });
  });
}
