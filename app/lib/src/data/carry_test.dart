/// Carry test: a guided field test that shows a message getting across a gap
/// in coverage. The link to a contact is checked, the contact goes out of
/// reach (a ping goes unanswered), a short message is sent, and the test
/// records when it is delivered.
///
/// The app only knows what its own radio reports: pings answered or not, and
/// the test message's own delivery steps. A pass means "sent while the other
/// radio did not answer, delivered later". It never says which radios passed
/// the message on.
///
/// A test is saved as the one sample of a [FieldReport], so it is kept, listed
/// and exported with the other field tests, finished or not.
library;

import 'field_reports.dart';
import 'models.dart';

/// Marks a field report sample as a carry test.
const kCarrySampleKind = 'carry-test';

/// Time between pings while waiting for the other radio to go out of reach.
/// The radio allows one ping every 5 s; this is slower, to respect airtime.
const Duration kCarryPingEvery = Duration(seconds: 30);

/// Most pings sent in one go while waiting for the gap. After that the app
/// stops pinging until asked to go on, so a forgotten test does not transmit
/// for hours.
const kCarryMaxPings = 40;

/// A delivery this soon after sending, with no report of the radio keeping the
/// message, counts as "there was no gap".
const Duration kCarryRightAway = Duration(seconds: 30);

/// Where a test is.
enum CarryPhase {
  /// Step 1: pinging the contact, to see the link work to begin with.
  checkingLink,

  /// Step 2: the link worked; pinging until a ping goes unanswered.
  waitingForGap,

  /// Step 3: the gap is confirmed and the test message is about to be sent.
  readyToSend,

  /// Steps 3 and 4: the message is sent; waiting for it to be delivered.
  watching,

  /// Step 5: there is a result, or the test was cancelled.
  done,
}

/// How a test went.
enum CarryOutcome {
  /// The message has not been sent yet.
  settingUp,

  /// Sent while the other radio did not answer; no delivery yet.
  waiting,

  /// Sent while the other radio did not answer, delivered later.
  carried,

  /// Delivered right away: the other radio was reachable after all.
  noGap,

  /// The radio refused the message, or sending was cancelled.
  notSent,

  /// The test was cancelled before a delivery was seen.
  cancelled,
}

/// What showed that the other radio was out of reach.
enum CarryGapSign {
  /// A ping went out and no answer came back.
  noAnswer,

  /// The radio refused to ping: it no longer hears the other radio directly.
  notHeard,
}

/// One carry test. Immutable: each event returns the test after it, or the
/// same object when the event changes nothing.
class CarryTest {
  /// Creates a test. Use [CarryTest.start] for a new one.
  const CarryTest({
    required this.peer,
    required this.peerName,
    required this.startedAt,
    this.linkAt,
    this.forwardDbm,
    this.reverseDbm,
    this.pings = 0,
    this.lastAnswerAt,
    this.gapAt,
    this.gapSign,
    this.text,
    this.clientMsgId,
    this.sentAt,
    this.heldAt,
    this.acceptedAt,
    this.deliveredAt,
    this.stoppedAt,
    this.problem,
  });

  /// A new test toward [peer], at step 1.
  factory CarryTest.start({required int peer, required String peerName, required DateTime now}) =>
      CarryTest(peer: peer, peerName: peerName, startedAt: now.toUtc());

  /// From [toSample]; null if [j] is not a carry test or is malformed.
  static CarryTest? fromSample(Map<String, Object?> j) {
    if (j['kind'] != kCarrySampleKind) return null;
    final peer = int.tryParse('${j['peer']}', radix: 16);
    final name = j['peerName'];
    final started = _time(j['startedAt']);
    if (peer == null || name is! String || started == null) return null;
    final sign = j['gapSign'];
    return CarryTest(
      peer: peer,
      peerName: name,
      startedAt: started,
      linkAt: _time(j['linkAt']),
      forwardDbm: _int(j['forwardDbm']),
      reverseDbm: _int(j['reverseDbm']),
      pings: _int(j['pings']) ?? 0,
      lastAnswerAt: _time(j['lastAnswerAt']),
      gapAt: _time(j['gapAt']),
      gapSign: CarryGapSign.values.where((s) => s.name == sign).firstOrNull,
      text: j['text'] is String ? j['text']! as String : null,
      clientMsgId: _int(j['clientMsgId']),
      sentAt: _time(j['sentAt']),
      heldAt: _time(j['heldAt']),
      acceptedAt: _time(j['acceptedAt']),
      deliveredAt: _time(j['deliveredAt']),
      stoppedAt: _time(j['stoppedAt']),
      problem: j['problem'] is String ? j['problem']! as String : null,
    );
  }

  /// The contact's node ID.
  final int peer;

  /// The contact's name when the test started.
  final String peerName;

  /// When the test started, UTC.
  final DateTime startedAt;

  /// When the first ping was answered, so the link worked to begin with.
  final DateTime? linkAt;

  /// How strongly the contact heard that first ping, dBm.
  final int? forwardDbm;

  /// How strongly our radio heard the answer to it, dBm.
  final int? reverseDbm;

  /// Pings sent while waiting for the gap, the unanswered one included.
  final int pings;

  /// When a ping was last answered.
  final DateTime? lastAnswerAt;

  /// When the first ping went unanswered: the gap is counted from here.
  final DateTime? gapAt;

  /// What showed the gap.
  final CarryGapSign? gapSign;

  /// The test message's text.
  final String? text;

  /// The test message's client message ID, to find it in the chat.
  final int? clientMsgId;

  /// When the test message was handed over for sending.
  final DateTime? sentAt;

  /// When our radio reported that it keeps the message until it hears the
  /// contact. Null when it never reported that.
  final DateTime? heldAt;

  /// When our radio reported that it sent the message to the mesh.
  final DateTime? acceptedAt;

  /// When the contact's radio confirmed the message, as heard by this app.
  final DateTime? deliveredAt;

  /// When the test was cancelled.
  final DateTime? stoppedAt;

  /// Why the message was not sent.
  final String? problem;

  /// Where the test is.
  CarryPhase get phase {
    if (stoppedAt != null || problem != null || deliveredAt != null) return CarryPhase.done;
    if (clientMsgId != null) return CarryPhase.watching;
    if (gapAt != null) return CarryPhase.readyToSend;
    if (linkAt != null) return CarryPhase.waitingForGap;
    return CarryPhase.checkingLink;
  }

  /// Whether nothing more will change.
  bool get finished => phase == CarryPhase.done;

  /// Whether our radio reported keeping the message.
  bool get held => heldAt != null;

  /// How it went, or how far it got.
  CarryOutcome get outcome {
    final delivered = deliveredAt;
    if (delivered != null) {
      final sent = sentAt;
      final quick = sent != null && delivered.difference(sent) < kCarryRightAway;
      return quick && !held ? CarryOutcome.noGap : CarryOutcome.carried;
    }
    if (problem != null) return CarryOutcome.notSent;
    if (stoppedAt != null) return CarryOutcome.cancelled;
    return clientMsgId == null ? CarryOutcome.settingUp : CarryOutcome.waiting;
  }

  /// Time from the first unanswered ping to delivery. Null until delivered.
  Duration? get gap {
    final from = gapAt, to = deliveredAt;
    if (from == null || to == null) return null;
    final d = to.difference(from);
    return d.isNegative ? Duration.zero : d;
  }

  /// Time from the first unanswered ping to [now], for a test still waiting.
  Duration? outOfReachFor(DateTime now) {
    final from = gapAt;
    if (from == null) return null;
    final d = (deliveredAt ?? stoppedAt ?? now).difference(from);
    return d.isNegative ? Duration.zero : d;
  }

  /// When anything last happened.
  DateTime get updatedAt {
    var last = startedAt;
    for (final t in [linkAt, lastAnswerAt, gapAt, sentAt, heldAt, acceptedAt, deliveredAt, stoppedAt]) {
      if (t != null && t.isAfter(last)) last = t;
    }
    return last;
  }

  /// A ping was answered at [now]. At step 1 this proves the link and moves to
  /// step 2; at step 2 the contact is still in reach.
  CarryTest pingAnswered(DateTime now, {int? forwardDbm, int? reverseDbm}) => switch (phase) {
    CarryPhase.checkingLink => _copy(linkAt: now, lastAnswerAt: now, forwardDbm: forwardDbm, reverseDbm: reverseDbm),
    CarryPhase.waitingForGap => _copy(pings: pings + 1, lastAnswerAt: now),
    _ => this,
  };

  /// A ping got no answer at [now]. At step 2 this confirms the gap. At step 1
  /// it changes nothing: the link has to work first.
  CarryTest pingMissed(DateTime now, CarryGapSign sign) =>
      phase == CarryPhase.waitingForGap ? _copy(pings: pings + 1, gapAt: now, gapSign: sign) : this;

  /// The test message was handed over for sending at [now].
  CarryTest sent({required int clientMsgId, required String text, required DateTime now}) =>
      phase == CarryPhase.readyToSend ? _copy(clientMsgId: clientMsgId, text: text, sentAt: now) : this;

  /// Reads the test message [m] at [now]: whether the radio keeps it, and
  /// whether it is delivered or refused. Times come from the message's own
  /// recorded steps when it has them, so a delivery seen while this screen was
  /// closed keeps its real time. A missing message (null) changes nothing.
  CarryTest observed(ChatMessage? m, DateTime now) {
    if (phase != CarryPhase.watching || m == null || !m.outgoing) return this;
    DateTime? step(JourneyKind kind) => m.journey.where((s) => s.kind == kind).lastOrNull?.at.toUtc();
    final sentNow = m.state == MsgState.sent;
    final heldAt = this.heldAt ?? step(JourneyKind.heldByRadio) ?? (sentNow && m.held ? now.toUtc() : null);
    final acceptedAt = this.acceptedAt ?? step(JourneyKind.accepted);
    final deliveredAt = m.state == MsgState.delivered ? (step(JourneyKind.delivered) ?? now.toUtc()) : null;
    String? problem;
    if (m.state == MsgState.failed) {
      final why = (m.error ?? '').trim();
      problem = m.journey.lastOrNull?.kind == JourneyKind.cancelled
          ? 'Sending was cancelled.'
          : why.isEmpty
          ? 'Your radio refused the message.'
          : 'Your radio refused the message: $why';
    }
    if (heldAt == this.heldAt && acceptedAt == this.acceptedAt && deliveredAt == null && problem == null) return this;
    return _copy(heldAt: heldAt, acceptedAt: acceptedAt, deliveredAt: deliveredAt, problem: problem);
  }

  /// The test was cancelled at [now]. A finished test stays as it is.
  CarryTest stopped(DateTime now) => finished ? this : _copy(stoppedAt: now);

  CarryTest _copy({
    DateTime? linkAt,
    int? forwardDbm,
    int? reverseDbm,
    int? pings,
    DateTime? lastAnswerAt,
    DateTime? gapAt,
    CarryGapSign? gapSign,
    String? text,
    int? clientMsgId,
    DateTime? sentAt,
    DateTime? heldAt,
    DateTime? acceptedAt,
    DateTime? deliveredAt,
    DateTime? stoppedAt,
    String? problem,
  }) => CarryTest(
    peer: peer,
    peerName: peerName,
    startedAt: startedAt,
    linkAt: linkAt?.toUtc() ?? this.linkAt,
    forwardDbm: forwardDbm ?? this.forwardDbm,
    reverseDbm: reverseDbm ?? this.reverseDbm,
    pings: pings ?? this.pings,
    lastAnswerAt: lastAnswerAt?.toUtc() ?? this.lastAnswerAt,
    gapAt: gapAt?.toUtc() ?? this.gapAt,
    gapSign: gapSign ?? this.gapSign,
    text: text ?? this.text,
    clientMsgId: clientMsgId ?? this.clientMsgId,
    sentAt: sentAt?.toUtc() ?? this.sentAt,
    heldAt: heldAt?.toUtc() ?? this.heldAt,
    acceptedAt: acceptedAt?.toUtc() ?? this.acceptedAt,
    deliveredAt: deliveredAt?.toUtc() ?? this.deliveredAt,
    stoppedAt: stoppedAt?.toUtc() ?? this.stoppedAt,
    problem: problem ?? this.problem,
  );

  /// The field report sample: every recorded fact, plus the result in words so
  /// an exported file reads without this app.
  Map<String, Object?> toSample() => {
    'at': updatedAt.toIso8601String(),
    'kind': kCarrySampleKind,
    'peer': peer.toRadixString(16).padLeft(8, '0'),
    'peerName': peerName,
    'startedAt': startedAt.toIso8601String(),
    'linkAt': ?linkAt?.toIso8601String(),
    'forwardDbm': ?forwardDbm,
    'reverseDbm': ?reverseDbm,
    'pings': pings,
    'lastAnswerAt': ?lastAnswerAt?.toIso8601String(),
    'gapAt': ?gapAt?.toIso8601String(),
    'gapSign': ?gapSign?.name,
    'text': ?text,
    'clientMsgId': ?clientMsgId,
    'sentAt': ?sentAt?.toIso8601String(),
    'heldAt': ?heldAt?.toIso8601String(),
    'acceptedAt': ?acceptedAt?.toIso8601String(),
    'deliveredAt': ?deliveredAt?.toIso8601String(),
    'stoppedAt': ?stoppedAt?.toIso8601String(),
    'problem': ?problem,
    'outcome': outcome.name,
    'heldByRadio': held,
    'gapSeconds': ?gap?.inSeconds,
    'result': carryHeadline(this),
    'details': carryLines(this),
  };
}

DateTime? _time(Object? v) => v is String ? DateTime.tryParse(v)?.toUtc() : null;

int? _int(Object? v) => v is int ? v : null;

String _hm(DateTime t) {
  final l = t.toLocal();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(l.hour)}:${two(l.minute)}';
}

/// The test message for a test whose gap was confirmed at [now]: generic
/// words and the local time, for example `Carry test 14:32`. It goes on air,
/// so it never names the app.
String carryTestText(DateTime now) => 'Carry test ${_hm(now)}';

/// A length of time in words: "45 s", "12 min", "3 h 5 min".
String carryDuration(Duration d) {
  if (d.isNegative) return '0 s';
  if (d.inSeconds < 90) return '${d.inSeconds} s';
  if (d.inMinutes < 90) return '${d.inMinutes} min';
  final min = d.inMinutes % 60;
  return min == 0 ? '${d.inHours} h' : '${d.inHours} h $min min';
}

/// A name for the saved test: "Carry test with Sam".
String carryReportName(String peerName) => 'Carry test with $peerName';

/// The result in one line.
String carryHeadline(CarryTest t) => switch (t.outcome) {
  CarryOutcome.carried => 'Carried across a ${carryDuration(t.gap ?? Duration.zero)} gap',
  CarryOutcome.noGap => 'Delivered, but there was no gap',
  CarryOutcome.waiting => 'Not delivered yet',
  CarryOutcome.notSent => 'Not sent',
  CarryOutcome.cancelled => 'Cancelled',
  CarryOutcome.settingUp => switch (t.phase) {
    CarryPhase.checkingLink => 'Checking the link',
    CarryPhase.waitingForGap => 'Waiting for the gap',
    _ => 'Sending the test message',
  },
};

/// The result in full: what was measured, and what the app cannot know.
/// With [now], a test still waiting also says for how long.
List<String> carryLines(CarryTest t, {DateTime? now}) {
  final name = t.peerName;
  final gapAt = t.gapAt;
  final gapLine = gapAt == null
      ? null
      : t.gapSign == CarryGapSign.notHeard
      ? 'Gap confirmed at ${_hm(gapAt)}: your radio no longer heard $name directly.'
      : 'Gap confirmed at ${_hm(gapAt)}: a ping to $name got no answer.';
  final heldLine = t.held
      ? 'Your radio reported that it was keeping the message until it heard $name.'
      : 'Your radio did not report keeping the message. It reports that only when it knows no position for '
            '$name and has not heard them for 5 minutes. The app cannot tell where the message waited.';
  const pingLimit =
      'A ping checks the direct link between the two radios only. The app cannot tell which radios '
      'passed the message on.';
  switch (t.outcome) {
    case CarryOutcome.carried:
      return [
        'Sent at ${_hm(t.sentAt ?? gapAt ?? t.startedAt)} while $name did not answer, delivered at ${_hm(t.deliveredAt!)}.',
        '${carryDuration(t.gap ?? Duration.zero)} passed between the first unanswered ping and the delivery.',
        ?gapLine,
        heldLine,
        'The delivery time is when this app heard the confirmation from your radio.',
        pingLimit,
      ];
    case CarryOutcome.noGap:
      final took = t.deliveredAt!.difference(t.sentAt ?? t.deliveredAt!);
      return [
        'A ping to $name went unanswered, but the message was delivered ${carryDuration(took)} after sending.',
        'Your radio did not report keeping it, so this does not show a message waiting for a gap to close.',
        pingLimit,
        'To try again, move the other radio further away or switch it off, and wait longer before bringing it back.',
      ];
    case CarryOutcome.waiting:
      return [
        'Sent at ${_hm(t.sentAt ?? gapAt ?? t.startedAt)} while $name did not answer.',
        if (now != null)
          if (t.outOfReachFor(now) case final d?) '${carryDuration(d)} since the first unanswered ping.',
        if (t.held)
          'Your radio reports that it is keeping the message until it hears $name.'
        else if (t.acceptedAt != null)
          'Your radio sent it to the mesh and has no confirmation yet. It did not report keeping it.'
        else
          'Your radio has not taken the message yet. It is sent by itself once a radio is connected.',
        'Bring the other radio back into reach or switch it on. Keep this app connected to your radio: '
            'the delivery time is when the app hears the confirmation.',
        'You can leave this screen. The test is saved and the result is filled in here.',
      ];
    case CarryOutcome.notSent:
      return [
        t.problem ?? 'The message was not sent.',
        ?gapLine,
        'Nothing was proven either way. Start a new test to try again.',
      ];
    case CarryOutcome.cancelled:
      return [
        'Cancelled at ${_hm(t.stoppedAt!)}.',
        if (t.sentAt != null) ...[
          'The test message was sent at ${_hm(t.sentAt!)} and no delivery was seen before the test was cancelled.',
          'The message itself is not cancelled. It stays in the chat with $name, where you can cancel sending.',
        ] else
          'No test message was sent.',
      ];
    case CarryOutcome.settingUp:
      return [if (t.linkAt != null) 'Link confirmed at ${_hm(t.linkAt!)}: $name answered a ping.', ?gapLine];
  }
}

/// How one of the five steps stands.
enum CarryStepState {
  /// Finished.
  done,

  /// The step the test is on.
  current,

  /// Not reached yet.
  todo,

  /// Never reached: the test ended first.
  skipped,
}

/// One of the five steps, for the checklist.
class CarryStep {
  /// Creates a step.
  const CarryStep(this.title, this.state, {this.detail});

  /// What the step is.
  final String title;

  /// How it stands.
  final CarryStepState state;

  /// What was measured, once known.
  final String? detail;

  /// The state as a word, so it is never shown by an icon or colour alone.
  String get stateWord => switch (state) {
    CarryStepState.done => 'Done',
    CarryStepState.current => 'Now',
    CarryStepState.todo => 'To do',
    CarryStepState.skipped => 'Not reached',
  };
}

/// The checklist for [t]: five steps and how each stands.
List<CarryStep> carrySteps(CarryTest t) {
  final name = t.peerName;
  final ended = t.finished && t.deliveredAt == null;
  CarryStepState at(bool done, bool current) => done
      ? CarryStepState.done
      : ended
      ? CarryStepState.skipped
      : current
      ? CarryStepState.current
      : CarryStepState.todo;
  final phase = t.phase;
  return [
    CarryStep(
      'Check the link to $name',
      at(t.linkAt != null, phase == CarryPhase.checkingLink),
      detail: t.linkAt == null ? null : '$name answered a ping at ${_hm(t.linkAt!)}.',
    ),
    CarryStep(
      'Take $name out of reach',
      at(t.gapAt != null, phase == CarryPhase.waitingForGap),
      detail: t.gapAt == null
          ? null
          : t.gapSign == CarryGapSign.notHeard
          ? 'Your radio stopped hearing $name at ${_hm(t.gapAt!)}.'
          : 'A ping got no answer at ${_hm(t.gapAt!)}.',
    ),
    CarryStep(
      'Send the test message',
      at(t.sentAt != null && t.problem == null, phase == CarryPhase.readyToSend),
      detail:
          t.problem ??
          (t.sentAt == null
              ? null
              : t.held
              ? '"${t.text}" sent at ${_hm(t.sentAt!)}. Your radio reported keeping it.'
              : '"${t.text}" sent at ${_hm(t.sentAt!)}.'),
    ),
    CarryStep(
      'Bring $name back',
      at(t.deliveredAt != null, phase == CarryPhase.watching),
      detail: t.deliveredAt == null ? null : 'Delivered at ${_hm(t.deliveredAt!)}.',
    ),
    CarryStep('Result', at(t.finished, false), detail: t.finished ? carryHeadline(t) : null),
  ];
}

/// The carry test saved in [r], or null if [r] is an ordinary field test.
CarryTest? carryTestOf(FieldReport r) {
  for (final s in r.samples) {
    final t = CarryTest.fromSample(s);
    if (t != null) return t;
  }
  return null;
}

/// [r] holding [t] as its one sample.
FieldReport withCarryTest(FieldReport r, CarryTest t) => r.copyWith(samples: [t.toSample()]);

/// [r] as it should be kept after an import: a carry test that was still
/// running on another phone is closed at [now], because its pings and its
/// test message belong to that phone, not this one.
FieldReport closeImportedCarryTest(FieldReport r, DateTime now) {
  final t = carryTestOf(r);
  return t == null || t.finished ? r : withCarryTest(r, t.stopped(now));
}
