/// Byte transports for the client link: TCP here, Bluetooth LE in `ble.dart`.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// [Transport.open] failed in a way retrying cannot fix: the user has to act.
class TransportFatalException implements Exception {
  /// Creates the exception.
  const TransportFatalException(this.reason);

  /// What to tell the user.
  final String reason;

  @override
  String toString() => reason;
}

/// The pairing between phone and node is gone or broken (the node's bonds
/// were cleared, the phone forgot it, or pairing keeps failing). Only pairing
/// again fixes it, so the link stops in a "pair again" state.
class TransportRepairException extends TransportFatalException {
  /// Creates the exception.
  const TransportRepairException(super.reason);
}

/// A transport that can check whether its node is nearby without connecting
/// (a Bluetooth scan). After repeated failures the link only probes, and
/// connects again once the node is seen.
abstract interface class ProbeTransport {
  /// Whether the node is in range now.
  Future<bool> probe();
}

/// One open byte stream to a node.
abstract interface class TransportConnection {
  /// Bytes from the node. Completes (done) when the link closes.
  Stream<Uint8List> get input;

  /// Sends bytes to the node. Errors surface on [input] or as a closed link.
  void write(List<int> bytes);

  /// Closes the link. Safe to call more than once.
  Future<void> close();
}

/// A connection that can measure the radio link between the phone and the node
/// (Bluetooth), separate from the node's own LoRa signal.
abstract interface class LinkSignalReader {
  /// The phone's reading of the node, whole dBm, or null if it can't be read now.
  Future<int?> readLinkSignalDbm();
}

/// Time that only moves forward and ignores clock changes. Tests pass a fake.
typedef MonotonicClock = Duration Function();

final Stopwatch _appClock = Stopwatch()..start();

/// The app's [MonotonicClock]: time since the app started.
Duration appMonotonicClock() => _appClock.elapsed;

/// Opens [TransportConnection]s to one node. Each reconnect calls [open] again.
abstract interface class Transport {
  /// Human-readable target, e.g. `192.168.1.20:47800`.
  String get label;

  /// Whether a session must be encrypted at the client-link layer: true for a
  /// network, where nothing else protects it.
  bool get needsEncryption;

  /// Opens a new connection, or throws.
  Future<TransportConnection> open();
}

/// A node address entered as `host:port`, `[v6]:port` or a bare port.
class TcpAddress {
  /// Creates an address.
  const TcpAddress(this.host, this.port);

  /// Host name or IP literal (no brackets).
  final String host;

  /// TCP port.
  final int port;

  /// Parses `host:port`, `[v6]:port` or `port` (meaning 127.0.0.1). Returns
  /// null if it is not valid.
  static TcpAddress? tryParse(String text) {
    final s = text.trim();
    if (s.isEmpty) return null;
    String host;
    String portText;
    if (s.startsWith('[')) {
      final end = s.indexOf(']');
      if (end < 0 || end + 1 >= s.length || s[end + 1] != ':') return null;
      host = s.substring(1, end);
      portText = s.substring(end + 2);
    } else {
      final colon = s.lastIndexOf(':');
      if (colon < 0) {
        host = '127.0.0.1';
        portText = s;
      } else {
        if (s.indexOf(':') != colon) return null; // bare IPv6 needs brackets
        host = s.substring(0, colon);
        portText = s.substring(colon + 1);
      }
    }
    final port = int.tryParse(portText);
    if (host.isEmpty || port == null || port < 1 || port > 65535) return null;
    if (host.contains(RegExp(r'\s'))) return null;
    return TcpAddress(host, port);
  }

  @override
  String toString() => host.contains(':') ? '[$host]:$port' : '$host:$port';
}

/// TCP transport (`ghostwaved --client-tcp`).
class TcpTransport implements Transport {
  /// Creates a transport for [address].
  TcpTransport(this.address, {this.connectTimeout = const Duration(seconds: 6)});

  /// Where the node listens.
  final TcpAddress address;

  /// How long [open] waits for the TCP handshake.
  final Duration connectTimeout;

  @override
  String get label => address.toString();

  @override
  bool get needsEncryption {
    if (address.host == 'localhost') return false;
    return !(InternetAddress.tryParse(address.host)?.isLoopback ?? false);
  }

  @override
  Future<TransportConnection> open() async {
    final socket = await Socket.connect(address.host, address.port, timeout: connectTimeout);
    socket.setOption(SocketOption.tcpNoDelay, true);
    _enableKeepalive(socket);
    return _TcpConnection(socket);
  }
}

class _TcpConnection implements TransportConnection {
  _TcpConnection(this._socket);

  final Socket _socket;
  bool _closed = false;

  @override
  Stream<Uint8List> get input => _socket;

  @override
  void write(List<int> bytes) {
    if (_closed) return;
    _socket.add(bytes);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _socket.close();
    } on SocketException {
      // already gone
    }
    _socket.destroy();
  }
}

/// Turns on TCP keepalive so the OS eventually notices a dead peer too. Dart
/// has no portable option for it, so this sets SO_KEEPALIVE by number; the
/// app-level heartbeat in `NodeLink` is what detects a dead link quickly.
void _enableKeepalive(Socket socket) {
  final soKeepalive = switch (Platform.operatingSystem) {
    'android' || 'linux' => 9,
    'ios' || 'macos' => 8,
    _ => null,
  };
  if (soKeepalive == null) return;
  try {
    socket.setRawOption(RawSocketOption.fromBool(RawSocketOption.levelSocket, soKeepalive, true));
  } on Object {
    // best effort
  }
}
