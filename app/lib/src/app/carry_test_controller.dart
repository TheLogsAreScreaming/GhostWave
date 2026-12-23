/// Runs carry tests: sends the pings and the test message, and keeps each
/// test's saved field report in step with what the radio reports. The rules
/// and the words live in `data/carry_test.dart`.
library;

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/carry_test.dart';
import '../data/field_reports.dart';
import '../data/models.dart';
import '../gen/ghostwave.pb.dart' as pb;
import '../link/session.dart';
import 'field_reports_controller.dart';
import 'mesh_controller.dart';
import 'providers.dart';

/// What the carry test runner is doing right now. The tests themselves are in
/// [fieldReportsProvider]; nothing here needs saving.
class CarryRunState {
  /// Creates the state.
  const CarryRunState({this.activeId, this.pinging = false, this.paused = false, this.error});

  /// The report ID of the test being pinged for, if any.
  final String? activeId;

  /// Whether a ping is on its way.
  final bool pinging;

  /// Whether pinging stopped after [kCarryMaxPings], until asked to go on.
  final bool paused;

  /// Why the last step did not work, in words for the user.
  final String? error;
}

/// Starts, resumes and cancels carry tests.
class CarryTestController extends Notifier<CarryRunState> {
  Timer? _timer;
  int _pingsThisRun = 0;
  bool _sending = false;

  @override
  CarryRunState build() {
    ref.onDispose(() => _timer?.cancel());
    // a delivery, or the saved tests arriving from disk, may finish a test
    ref.listen(meshProvider.select((m) => m.messages), (_, _) => observeAll());
    ref.listen(fieldReportsProvider.select((s) => s.loaded), (_, _) => observeAll());
    return const CarryRunState();
  }

  DateTime _now() => ref.read(clockProvider)();

  FieldReport? _report(String id) => ref.read(fieldReportsProvider).byId(id);

  CarryTest? _test(String id) {
    final r = _report(id);
    return r == null ? null : carryTestOf(r);
  }

  void _save(String id, CarryTest t) {
    final r = _report(id);
    if (r != null) ref.read(fieldReportsProvider.notifier).update(withCarryTest(r, t));
  }

  void _set({String? activeId, bool? pinging, bool? paused, String? error}) {
    if (!ref.mounted) return;
    state = CarryRunState(
      activeId: activeId ?? state.activeId,
      pinging: pinging ?? state.pinging,
      paused: paused ?? state.paused,
      error: error,
    );
  }

  ChatMessage? _message(CarryTest t) {
    for (final m in ref.read(meshProvider).messages[t.peer] ?? const <ChatMessage>[]) {
      if (m.outgoing && m.clientMsgId == t.clientMsgId) return m;
    }
    return null;
  }

  /// Whether the test message of [t] is still in the chat. When it is not,
  /// its delivery cannot be read.
  bool hasMessage(CarryTest t) => t.clientMsgId == null || _message(t) != null;

  /// Reads the test message of every test that waits for a delivery.
  void observeAll() {
    if (!ref.mounted) return;
    final now = _now();
    for (final r in ref.read(fieldReportsProvider).reports) {
      final t = carryTestOf(r);
      if (t == null || t.phase != CarryPhase.watching) continue;
      final next = t.observed(_message(t), now);
      if (!identical(next, t)) ref.read(fieldReportsProvider.notifier).update(withCarryTest(r, next));
    }
  }

  /// Starts a test toward [peer] and sends the first ping. Returns the new
  /// report's ID, or null (with [CarryRunState.error] set) if it cannot start.
  String? start(int peer) {
    final mesh = ref.read(meshProvider.notifier);
    if (ref.read(nodeLinkProvider).session == null) {
      _set(error: 'Connect to a radio first.');
      return null;
    }
    if (!mesh.nodeCanLinkPing) {
      _set(error: 'This radio cannot ping from the app, so the test cannot confirm a gap. Update its firmware.');
      return null;
    }
    final now = _now();
    final name = ref.read(meshProvider).nameOf(peer);
    final r = ref.read(fieldReportsProvider.notifier).start(name: carryReportName(name), now: now);
    if (r == null) {
      _set(error: '$kMaxReports tests are saved already. Delete one to start another.');
      return null;
    }
    _save(r.id, CarryTest.start(peer: peer, peerName: name, now: now));
    resume(r.id);
    return r.id;
  }

  /// Carries on with test [id] from wherever it is: pings again, sends the
  /// test message, or reads its delivery. Safe to call again.
  void resume(String id) {
    final t = _test(id);
    if (t == null) return;
    _activate(id);
    switch (t.phase) {
      case CarryPhase.checkingLink:
        if (!state.pinging && state.error == null) unawaited(_ping(id));
      case CarryPhase.waitingForGap:
        if (!state.pinging && !state.paused && !(_timer?.isActive ?? false)) unawaited(_ping(id));
      case CarryPhase.readyToSend:
        unawaited(_send(id));
      case CarryPhase.watching:
        observeAll();
      case CarryPhase.done:
        break;
    }
  }

  void _activate(String id) {
    if (state.activeId == id) return;
    _timer?.cancel();
    _timer = null;
    _pingsThisRun = 0;
    state = CarryRunState(activeId: id, pinging: state.pinging);
  }

  /// Pings now for test [id]: the "Ping again" and "It's out of reach now"
  /// buttons. The gap still needs this ping to go unanswered.
  Future<void> pingNow(String id) {
    _activate(id);
    _timer?.cancel();
    _pingsThisRun = 0;
    _set(paused: false);
    return _ping(id);
  }

  Future<void> _ping(String id) async {
    if (state.pinging || state.activeId != id) return;
    final before = _test(id);
    if (before == null) return;
    if (before.phase != CarryPhase.checkingLink && before.phase != CarryPhase.waitingForGap) return;
    final name = before.peerName;
    _timer?.cancel();
    _set(pinging: true);
    String? error;
    LinkPingOutcome? outcome;
    var notHeard = false;
    try {
      outcome = await ref.read(meshProvider.notifier).linkPing(before.peer);
    } on NodeError catch (e) {
      if (e.code == pb.Error_Code.NOT_FOUND) {
        notHeard = true;
      } else if (e.code == pb.Error_Code.RATE_LIMITED) {
        error = 'Your radio allows one ping every 5 seconds. Try again in a moment.';
      } else {
        error = 'Ping not sent: ${e.message}';
      }
    } on StateError {
      error = 'Ping not sent. Connect to a radio that can ping from the app.';
    } on Object catch (e) {
      error = 'Ping not sent: $e';
    }
    if (!ref.mounted) return;
    _pingsThisRun++;
    final now = _now();
    // the test may have been cancelled or deleted while the ping was out
    final t = _test(id);
    if (t == null || t.finished) {
      _set(pinging: false);
      return;
    }
    var next = t;
    if (outcome != null && outcome.answered) {
      next = t.pingAnswered(now, forwardDbm: outcome.forwardDbm, reverseDbm: outcome.reverseDbm);
    } else if (outcome != null || notHeard) {
      next = t.pingMissed(now, notHeard ? CarryGapSign.notHeard : CarryGapSign.noAnswer);
      if (t.phase == CarryPhase.checkingLink) {
        error = notHeard
            ? 'Your radio does not hear $name directly. This test needs a direct link to start from. '
                  'Bring the two radios closer and ping again.'
            : 'No answer from $name. The test needs one answered ping to start from. '
                  'Check that their radio is on and in reach, then ping again.';
      }
    }
    if (!identical(next, t)) _save(id, next);
    final paused = next.phase == CarryPhase.waitingForGap && _pingsThisRun >= kCarryMaxPings;
    if (state.activeId != id) {
      // another test was opened while this ping was out: carry on with that one
      _set(pinging: false);
      if (state.activeId case final other?) resume(other);
      return;
    }
    _set(pinging: false, paused: paused, error: error);
    if (next.phase == CarryPhase.waitingForGap && !paused) {
      _timer = Timer(kCarryPingEvery, () => unawaited(_ping(id)));
    } else if (next.phase == CarryPhase.readyToSend) {
      await _send(id);
    }
  }

  Future<void> _send(String id) async {
    if (_sending) return;
    final t = _test(id);
    if (t == null || t.phase != CarryPhase.readyToSend) return;
    _sending = true;
    try {
      final now = _now();
      final text = carryTestText(now);
      final cmid = await ref.read(meshProvider.notifier).sendText(t.peer, text);
      if (!ref.mounted) return;
      final cur = _test(id);
      if (cur == null) return;
      final next = cur.sent(clientMsgId: cmid, text: text, now: now);
      _save(id, next.observed(_message(next), _now()));
    } finally {
      _sending = false;
    }
  }

  /// Cancels test [id]. A test message already sent stays in the chat.
  void cancel(String id) {
    final t = _test(id);
    if (t == null || t.finished) return;
    if (state.activeId == id) {
      _timer?.cancel();
      _timer = null;
      state = const CarryRunState();
    }
    _save(id, t.stopped(_now()));
  }

  /// Forgets test [id] here (its report is being deleted).
  void forget(String id) {
    if (state.activeId != id) return;
    _timer?.cancel();
    _timer = null;
    state = const CarryRunState();
  }
}

/// The carry test runner.
final carryTestProvider = NotifierProvider<CarryTestController, CarryRunState>(CarryTestController.new);
