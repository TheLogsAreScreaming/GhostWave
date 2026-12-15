/// Keeps one node connected: opens the transport, runs the `Hello` handshake,
/// and reconnects with backoff when the link drops.
library;

import 'dart:async';

import '../gen/ghostwave.pb.dart' as pb;
import 'session.dart';
import 'transport.dart';

/// Where the link is.
sealed class LinkState {
  const LinkState();
}

/// No target set, or the user disconnected.
final class LinkIdle extends LinkState {
  /// Creates the state.
  const LinkIdle();
}

/// Opening the transport or waiting for `NodeInfo`.
final class LinkConnecting extends LinkState {
  /// Creates the state.
  const LinkConnecting(this.target, this.attempt);

  /// Transport label.
  final String target;

  /// 1 for the first try after a (re)start.
  final int attempt;
}

/// Handshake done.
final class LinkUp extends LinkState {
  /// Creates the state.
  const LinkUp(this.target, this.info, this.session);

  /// Transport label.
  final String target;

  /// The node's identity.
  final pb.NodeInfo info;

  /// The live session; use it for requests.
  final LinkSession session;
}

/// The link dropped or could not open; another try is scheduled.
final class LinkWaiting extends LinkState {
  /// Creates the state.
  const LinkWaiting(this.target, this.reason, this.retryIn, {this.probing = false});

  /// After repeated failures: only looking for the node (a Bluetooth scan),
  /// and connecting once it is seen.
  final bool probing;

  /// Transport label.
  final String target;

  /// Why the last attempt failed.
  final String reason;

  /// Delay before the next attempt.
  final Duration retryIn;
}

/// Stopped for good until the user acts (e.g. protocol version mismatch).
/// [LinkNeedsRepair] is the Bluetooth-pairing case of it.
class LinkFailed extends LinkState {
  /// Creates the state.
  const LinkFailed(this.target, this.reason);

  /// Transport label.
  final String target;

  /// Why.
  final String reason;
}

/// The Bluetooth pairing is gone or keeps failing (bond removed on the node
/// or the phone). Retrying would only repeat the failure and the system's
/// passkey dialog, so the link stops until the user pairs again. A
/// [LinkFailed], so everything that handles a stopped link handles this too.
final class LinkNeedsRepair extends LinkFailed {
  /// Creates the state.
  const LinkNeedsRepair(super.target, super.reason);
}

/// The node wants a PIN we do not have, or ours was wrong. Waits for the user.
final class LinkNeedsPin extends LinkState {
  /// Creates the state.
  const LinkNeedsPin(this.target, {this.wrong = false});

  /// Transport label.
  final String target;

  /// The PIN we tried was refused.
  final bool wrong;
}

/// Delays between reconnect attempts, by attempt number (the last repeats).
const List<Duration> kReconnectBackoff = <Duration>[
  Duration(seconds: 1),
  Duration(seconds: 2),
  Duration(seconds: 5),
  Duration(seconds: 10),
  Duration(seconds: 20),
];

/// In the background, once reconnecting has failed for this long, retries
/// slow down to [kBackgroundSlowRetry]: each attempt wakes the radio (a
/// Bluetooth connect or a socket), and a node that has been gone this long is
/// usually out of range or off. Coming back to the app retries at once.
const Duration kSlowRetryAfter = Duration(minutes: 5);

/// The retry delay in the background after [kSlowRetryAfter].
const Duration kBackgroundSlowRetry = Duration(seconds: 60);

/// How often a live link is checked with a `GetStatus` ping.
const Duration kHeartbeatEvery = Duration(seconds: 15);

/// How long a ping may go unanswered before the link counts as dead.
const Duration kHeartbeatTimeout = Duration(seconds: 10);

/// After this many failed attempts in a row, a transport that can probe
/// ([ProbeTransport], Bluetooth) only looks for the node at each retry, and
/// connects when it is seen.
const int kProbeAfterFailures = 5;

/// The connection manager. Plain Dart; one per app.
///
/// A TCP link can die without either side noticing (phone screen off, Wi-Fi
/// power save, access-point roaming): the socket stays "open" but nothing
/// arrives. So while the link is up it pings the node every [heartbeatEvery];
/// no reply within [heartbeatTimeout] closes the session as "link timed out",
/// and the normal backoff reconnect takes over.
class NodeLink {
  /// Creates the manager. [clientName] goes into `Hello`.
  NodeLink({
    this.clientName = 'GhostWave app',
    this.backoff = kReconnectBackoff,
    this.heartbeatEvery = kHeartbeatEvery,
    this.heartbeatTimeout = kHeartbeatTimeout,
    this.slowRetryAfter = kSlowRetryAfter,
    this.backgroundSlowRetry = kBackgroundSlowRetry,
    this.probeAfterFailures = kProbeAfterFailures,
    DateTime Function()? clock,
  }) : _now = clock ?? DateTime.now;

  /// See [kProbeAfterFailures].
  final int probeAfterFailures;

  /// See [kSlowRetryAfter].
  final Duration slowRetryAfter;

  /// See [kBackgroundSlowRetry].
  final Duration backgroundSlowRetry;

  final DateTime Function() _now;

  /// The app is in the background: long outages retry less often.
  bool inBackground = false;

  /// When reconnecting started failing; null while up or not trying.
  DateTime? _failingSince;

  /// The saved PIN for a target, if any.
  Future<String?> Function(String target)? pinFor;

  /// A saved PIN was refused.
  Future<void> Function(String target)? onBadPin;

  /// Ping interval while the link is up.
  final Duration heartbeatEvery;

  /// Ping reply deadline.
  final Duration heartbeatTimeout;

  /// Sent in `Hello` (node logs only).
  final String clientName;

  /// Reconnect delays.
  final List<Duration> backoff;

  final StreamController<LinkState> _states = StreamController<LinkState>.broadcast(sync: true);
  final StreamController<pb.FromRadio> _events = StreamController<pb.FromRadio>.broadcast(sync: true);
  final StreamController<pb.Status> _heartbeats = StreamController<pb.Status>.broadcast(sync: true);
  LinkState _state = const LinkIdle();
  Transport? _transport;
  int _generation = 0;
  Timer? _retry;
  Timer? _heartbeat;
  bool _pinging = false;
  Duration? _lastRoundTrip;

  /// How long the last answered heartbeat took, there and back. Null until one
  /// is answered on the current link.
  Duration? get lastRoundTrip => _lastRoundTrip;

  /// Current state.
  LinkState get state => _state;

  /// State changes.
  Stream<LinkState> get states => _states.stream;

  /// Unsolicited node events from whichever session is live.
  Stream<pb.FromRadio> get events => _events.stream;

  /// The `Status` from each heartbeat that was answered.
  Stream<pb.Status> get heartbeats => _heartbeats.stream;

  /// The live session, or null.
  LinkSession? get session => switch (_state) {
    LinkUp(:final session) => session,
    _ => null,
  };

  /// Connects to [transport] (dropping any current link) and keeps it up.
  void connect(Transport transport) {
    _failingSince = null;
    _stopCurrent();
    _transport = transport;
    unawaited(_attempt(++_generation, 1));
  }

  /// Checks the link now (app back in the foreground, network changed): pings
  /// a live link, or reconnects at once, with the backoff reset, if it is
  /// waiting to retry. A stopped link ([LinkFailed]) is left to the user.
  void checkNow() {
    final s = _state;
    if (s is LinkUp) {
      unawaited(_ping(_generation, s.session));
    } else if (s is LinkWaiting) {
      retryNow();
    }
  }

  /// Asks the node for its `NodeInfo` again on the live session (after a
  /// rename) and republishes [LinkUp] with it. No-op without a link.
  Future<void> rehello() async {
    final s = _state;
    if (s is! LinkUp) return;
    final gen = _generation;
    final info = await s.session.hello(clientName);
    if (gen != _generation || _state is! LinkUp) return;
    _set(LinkUp(s.target, info, s.session));
  }

  /// Retries now if waiting or failed.
  void retryNow() {
    final t = _transport;
    if (t == null || _state is LinkUp || _state is LinkConnecting) return;
    _stopCurrent();
    unawaited(_attempt(++_generation, 1));
  }

  /// Drops the link and stops reconnecting.
  void disconnect() {
    _failingSince = null;
    _stopCurrent();
    _transport = null;
    _generation++;
    _set(const LinkIdle());
  }

  void _stopCurrent() {
    _retry?.cancel();
    _retry = null;
    _heartbeat?.cancel();
    _heartbeat = null;
    final s = session;
    _generation++;
    if (s != null) unawaited(s.close());
  }

  Future<void> _attempt(int gen, int attempt) async {
    final t = _transport;
    if (t == null || gen != _generation) return;
    _set(LinkConnecting(t.label, attempt));
    LinkSession? s;
    try {
      final conn = await t.open();
      if (gen != _generation) {
        await conn.close();
        return;
      }
      s = LinkSession(conn);
      final sub = s.events.listen((e) {
        if (gen == _generation && !_events.isClosed) _events.add(e);
      });
      final info = await s.hello(
        clientName,
        pinFor: () async => pinFor?.call(t.label),
        requireEncrypted: t.needsEncryption,
      );
      if (gen != _generation) {
        await s.close();
        return;
      }
      _lastRoundTrip = null;
      _failingSince = null;
      _set(LinkUp(t.label, info, s));
      final live = s;
      _heartbeat?.cancel();
      _heartbeat = Timer.periodic(heartbeatEvery, (_) => unawaited(_ping(gen, live)));
      final reason = await s.done;
      _heartbeat?.cancel();
      _heartbeat = null;
      unawaited(sub.cancel());
      if (gen != _generation) return;
      _scheduleRetry(gen, 1, reason);
    } on TransportRepairException catch (e) {
      await s?.close();
      if (gen == _generation) _set(LinkNeedsRepair(t.label, e.reason));
    } on TransportFatalException catch (e) {
      await s?.close();
      if (gen == _generation) _set(LinkFailed(t.label, e.reason));
    } on PinRequiredException {
      await s?.close();
      if (gen == _generation) _set(LinkNeedsPin(t.label));
    } on NodeError catch (e) {
      await s?.close();
      if (gen != _generation) return;
      if (e.code == pb.Error_Code.BAD_PIN) {
        await onBadPin?.call(t.label);
        if (gen == _generation) _set(LinkNeedsPin(t.label, wrong: true));
      } else if (e.code == pb.Error_Code.BAD_VERSION) {
        _set(LinkFailed(t.label, e.message));
      } else {
        _scheduleRetry(gen, attempt + 1, e.message);
      }
    } on Object catch (e) {
      await s?.close();
      if (gen != _generation) return;
      final reason = s != null && s.isClosed ? await s.done : _describe(e);
      if (reason.contains('protocol version')) {
        _set(LinkFailed(t.label, reason));
      } else {
        _scheduleRetry(gen, attempt + 1, reason);
      }
    }
  }

  Future<void> _ping(int gen, LinkSession s) async {
    if (_pinging || s.isClosed || gen != _generation) return;
    _pinging = true;
    try {
      final sent = Stopwatch()..start();
      final r = await s.request(pb.ToRadio(getStatus: pb.GetStatus()), timeout: heartbeatTimeout);
      if (gen == _generation && !s.isClosed) {
        _lastRoundTrip = sent.elapsed;
        _heartbeats.add(r.status);
      }
    } on ReplyTimeoutException {
      if (gen == _generation && !s.isClosed) {
        await s.close(reason: 'link timed out (no reply in ${heartbeatTimeout.inSeconds} s)');
      }
    } on NodeError {
      // the node answered, so the link is alive
    } on LinkClosedException {
      // already closing; the reconnect logic handles it
    } finally {
      _pinging = false;
    }
  }

  void _scheduleRetry(int gen, int attempt, String reason) {
    final t = _transport;
    if (t == null) return;
    final since = _failingSince ??= _now();
    var delay = backoff[(attempt - 1).clamp(0, backoff.length - 1)];
    if (inBackground && _now().difference(since) >= slowRetryAfter && delay < backgroundSlowRetry) {
      delay = backgroundSlowRetry;
    }
    final probing = t is ProbeTransport && attempt > probeAfterFailures;
    _set(LinkWaiting(t.label, reason, delay, probing: probing));
    _retry = Timer(delay, () => unawaited(probing ? _probe(gen, attempt) : _attempt(gen, attempt)));
  }

  /// A retry after repeated failures: look for the node first, and connect
  /// only if it is there. Not seen: wait the same delay and look again.
  Future<void> _probe(int gen, int attempt) async {
    final t = _transport;
    if (t is! ProbeTransport || gen != _generation) return;
    bool seen;
    try {
      seen = await (t as ProbeTransport).probe();
    } on Object {
      seen = false;
    }
    if (gen != _generation) return;
    if (seen) {
      await _attempt(gen, attempt);
    } else {
      _scheduleRetry(gen, attempt, 'not seen nearby; looking for it');
    }
  }

  static String _describe(Object e) {
    final s = e.toString();
    return s.length > 160 ? '${s.substring(0, 160)}…' : s;
  }

  void _set(LinkState s) {
    _state = s;
    if (!_states.isClosed) _states.add(s);
  }

  /// Releases everything.
  Future<void> dispose() async {
    disconnect();
    await _states.close();
    await _events.close();
    await _heartbeats.close();
  }
}
