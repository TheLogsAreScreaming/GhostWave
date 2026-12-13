/// Bluetooth LE transport for the client link (`docs/CLIENT_PROTOCOL.md` §9).
/// Plain Dart: the platform plugin sits behind [BleRadio], so tests use a fake.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'transport.dart';

/// GhostWave GATT service.
const String kBleService = '47570001-eea4-45e8-ac37-ff6530d92471';

/// App → node characteristic (write with response).
const String kBleToRadio = '47570002-eea4-45e8-ac37-ff6530d92471';

/// Node → app characteristic (notify).
const String kBleFromRadio = '47570003-eea4-45e8-ac37-ff6530d92471';

/// The ATT MTU to ask for (what the node offers).
const int kBleWantMtu = 247;

/// The default ATT MTU, if the exchange fails.
const int kBleMinMtu = 23;

/// Longest single write the node accepts.
const int kBleMaxWrite = 244;

/// Whether the phone's Bluetooth can be used.
enum BleAvailability {
  /// Ready.
  on,

  /// Switched off.
  off,

  /// The app lacks permission.
  unauthorized,

  /// No Bluetooth LE on this phone.
  unsupported,

  /// Not known yet.
  unknown,
}

/// A node seen while scanning.
class BleAdvert {
  /// Creates a sighting.
  const BleAdvert(this.id, this.name, this.rssi);

  /// Platform device ID.
  final String id;

  /// Advertised name (`GhostWave-a11b`).
  final String name;

  /// Signal strength, dBm.
  final int rssi;
}

/// Pairing failed or the bond is gone. Retrying would only repeat the failure
/// (and the system's passkey dialog), so the user has to act.
class BleAuthException implements Exception {
  /// Creates the exception.
  const BleAuthException();
}

/// The phone reached the node but cannot see GhostWave's service: it is still
/// using a pairing (and cached service list) from earlier firmware.
class BleStaleBondException implements Exception {
  /// Creates the exception.
  const BleStaleBondException();
}

/// The user refused the Bluetooth permissions.
class BlePermissionException implements Exception {
  /// Creates the exception.
  const BlePermissionException();
}

/// One open GATT connection.
abstract interface class BleLink {
  /// Negotiates the ATT MTU; returns the result.
  Future<int> negotiateMtu(int want);

  /// FromRadio notifications. Only those after [subscribe] arrive.
  Stream<Uint8List> get notifications;

  /// Enables FromRadio notifications. On a new node this is what starts
  /// pairing, so it can take as long as the passkey entry. Throws
  /// [BleAuthException] if pairing fails.
  Future<void> subscribe();

  /// Writes to ToRadio, with response.
  Future<void> write(Uint8List bytes);

  /// Completes when the link drops.
  Future<void> get disconnected;

  /// The phone's signal reading of the connected node, dBm.
  Future<int> readRssi();

  /// Disconnects.
  Future<void> close();
}

/// The phone's Bluetooth.
abstract interface class BleRadio {
  /// Current state.
  Future<BleAvailability> availability();

  /// Asks for what scanning and connecting need. Throws [BlePermissionException].
  Future<void> ensurePermissions();

  /// GhostWave nodes in range, repeated as they advertise, until cancelled.
  Stream<BleAdvert> scan();

  /// Connects to a node and discovers its services.
  Future<BleLink> connect(String id);
}

/// A remembered Bluetooth node. Stored as `ble:<id>|<name>`, next to `host:port`.
class BleNodeRef {
  /// Creates a reference.
  const BleNodeRef(this.id, this.name);

  /// Parses [encode] output; null for anything else.
  static BleNodeRef? tryParse(String text) {
    if (!text.startsWith('ble:')) return null;
    final rest = text.substring(4);
    final bar = rest.indexOf('|');
    if (bar <= 0) return null;
    return BleNodeRef(rest.substring(0, bar), rest.substring(bar + 1));
  }

  /// Platform device ID.
  final String id;

  /// Display name.
  final String name;

  /// The stored form.
  String encode() => 'ble:$id|$name';
}

/// How long a scan looks for the node before a connect (and per probe).
const Duration kBleScanWindow = Duration(seconds: 8);

/// A sighting this recent counts as fresh: [BleTransport.open] connects
/// without scanning again.
const Duration kBleSeenFresh = Duration(seconds: 10);

/// The node was not seen advertising during the scan before a connect.
/// Retried: it comes back into range, powers on, or the phone that held it
/// lets go.
class BleNotSeenException implements Exception {
  /// Creates the exception.
  const BleNotSeenException();

  @override
  String toString() => 'not seen nearby (no Bluetooth advertising from it)';
}

/// [Transport] over Bluetooth LE. Each [open] is a fresh GATT connection, so
/// `NodeLink`'s heartbeat and reconnect work exactly as they do on TCP.
///
/// Each [open] first scans for the node and connects only once it is seen
/// advertising: a connect to a cached device ID that is out of range can hang
/// for the platform's whole connect timeout, and a node advertises only while
/// no phone is connected to it. [probe] is that scan alone.
class BleTransport implements Transport, ProbeTransport {
  /// Creates a transport to [node].
  BleTransport(
    this.node,
    this.radio, {
    this.scanBeforeConnect = true,
    this.scanWindow = kBleScanWindow,
    DateTime Function()? clock,
  }) : _now = clock ?? DateTime.now;

  /// The node.
  final BleNodeRef node;

  /// The phone's Bluetooth.
  final BleRadio radio;

  /// Scan for the node before each connect.
  final bool scanBeforeConnect;

  /// See [kBleScanWindow].
  final Duration scanWindow;

  final DateTime Function() _now;
  DateTime? _seenAt;

  @override
  Future<bool> probe() async {
    if (await radio.availability() != BleAvailability.on) return false;
    return _scanFor();
  }

  Future<bool> _scanFor() async {
    try {
      await radio.scan().firstWhere((a) => a.id == node.id).timeout(scanWindow);
      _seenAt = _now();
      return true;
    } on Object {
      return false;
    }
  }

  static const String _authHelp =
      'Bluetooth pairing failed. Type the passkey the node shows: a new one each time, on its screen, or on '
      'its USB serial console if it has no screen (or the fixed key set on the node). Try again. '
      'If the node\'s pairings were cleared, first forget it in Android\'s Bluetooth settings.';

  static const String _staleHelp =
      'This phone is using an old Bluetooth pairing for this node, from earlier firmware. In Android\'s '
      'Bluetooth settings, forget the node, then connect again and type the passkey the node shows.';

  @override
  String get label => node.name;

  // pairing already encrypts and authenticates the link (CLIENT_PROTOCOL §7)
  @override
  bool get needsEncryption => false;

  @override
  Future<TransportConnection> open() async {
    switch (await radio.availability()) {
      case BleAvailability.off:
        throw StateError('Bluetooth is off'); // retried: recovers when it is switched on
      case BleAvailability.unauthorized:
        throw const TransportFatalException('Bluetooth permission is off. Allow Nearby devices for GhostWave.');
      case BleAvailability.unsupported:
        throw const TransportFatalException('This phone has no Bluetooth LE.');
      case BleAvailability.on:
      case BleAvailability.unknown:
        break;
    }
    final seen = _seenAt;
    final fresh = seen != null && _now().difference(seen) < kBleSeenFresh;
    _seenAt = null;
    if (scanBeforeConnect && !fresh && !await _scanFor()) throw const BleNotSeenException();
    _seenAt = null;
    final link = await radio.connect(node.id);
    int mtu;
    try {
      mtu = await link.negotiateMtu(kBleWantMtu);
    } on Object {
      mtu = kBleMinMtu;
    }
    final conn = _BleConnection(link, mtu);
    try {
      await link.subscribe();
    } on BleAuthException {
      await conn.close();
      throw const TransportRepairException(_authHelp);
    } on BleStaleBondException {
      await conn.close();
      throw const TransportRepairException(_staleHelp);
    } on Object {
      await conn.close();
      rethrow;
    }
    return conn;
  }
}

class _BleConnection implements TransportConnection, LinkSignalReader {
  _BleConnection(this._link, int mtu) : _chunk = math.max(1, math.min(mtu - 3, kBleMaxWrite)) {
    // listening before subscribe(), so the first notification is not lost
    _notes = _link.notifications.listen(_in.add, onError: (Object _) => _finish());
    unawaited(_link.disconnected.then((_) => _finish(), onError: (Object _) => _finish()));
  }

  final BleLink _link;
  final int _chunk;
  final StreamController<Uint8List> _in = StreamController<Uint8List>();
  late final StreamSubscription<Uint8List> _notes;
  Future<void> _writes = Future<void>.value();
  bool _closed = false;

  @override
  Stream<Uint8List> get input => _in.stream;

  /// Writes go one at a time, in order: a frame may span several.
  @override
  void write(List<int> bytes) {
    if (_closed) return;
    final data = Uint8List.fromList(bytes);
    _writes = _writes
        .then((_) async {
          for (var off = 0; off < data.length && !_closed; off += _chunk) {
            await _link.write(Uint8List.sublistView(data, off, math.min(off + _chunk, data.length)));
          }
        })
        .catchError((Object _) => _finish());
  }

  void _finish() {
    if (_closed) return;
    _closed = true;
    unawaited(_notes.cancel());
    unawaited(_in.close());
    unawaited(_link.close().catchError((Object _) {}));
  }

  @override
  Future<void> close() async => _finish();

  @override
  Future<int?> readLinkSignalDbm() async {
    if (_closed) return null;
    final v = await _link.readRssi();
    // 0 and positive values are "no reading" on some phones
    return v < 0 && v > -130 ? v : null;
  }
}
