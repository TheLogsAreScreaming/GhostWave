// Carry test rules: the steps happen in order, a gap needs a ping that went
// unanswered, the outcome only claims what the radio reported, and a test
// survives being saved in a field report at any step.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/data/carry_test.dart';
import 'package:ghostwave_app/src/data/field_reports.dart';
import 'package:ghostwave_app/src/data/models.dart';

const int sam = 0xCAFE0002;

/// Local wall-clock time on the test day, so the words do not depend on the
/// machine's time zone.
DateTime at(int h, int m, [int s = 0]) => DateTime(2026, 11, 20, h, m, s);

CarryTest fresh() => CarryTest.start(peer: sam, peerName: 'Sam', now: at(14, 20));

/// A test whose link is confirmed (step 2).
CarryTest linked() => fresh().pingAnswered(at(14, 21), forwardDbm: -97, reverseDbm: -104);

/// A test whose gap is confirmed (step 3, not sent yet).
CarryTest gapped() => linked().pingMissed(at(14, 32), CarryGapSign.noAnswer);

/// A test whose message is on its way (step 4).
CarryTest sent() => gapped().sent(clientMsgId: 77, text: carryTestText(at(14, 32)), now: at(14, 32, 1));

ChatMessage msg({
  MsgState state = MsgState.sent,
  bool held = false,
  List<JourneyStep> journey = const [],
  String? error,
  bool outgoing = true,
}) => ChatMessage(
  peer: sam,
  outgoing: outgoing,
  text: 'Carry test 14:32',
  at: at(14, 32, 1),
  state: state,
  clientMsgId: 77,
  held: held,
  journey: journey,
  error: error,
);

void main() {
  group('steps', () {
    test('a new test checks the link first', () {
      final t = fresh();
      expect(t.phase, CarryPhase.checkingLink);
      expect(t.outcome, CarryOutcome.settingUp);
      expect(t.finished, isFalse);
      expect(carryHeadline(t), 'Checking the link');
      expect(t.startedAt.isUtc, isTrue);
    });

    test('an unanswered first ping does not start the test, and never counts as a gap', () {
      final t = fresh();
      expect(identical(t.pingMissed(at(14, 21), CarryGapSign.noAnswer), t), isTrue);
      expect(identical(t.pingMissed(at(14, 21), CarryGapSign.notHeard), t), isTrue);
      expect(t.gapAt, isNull);
    });

    test('an answered first ping confirms the link and keeps both signal readings', () {
      final t = linked();
      expect(t.phase, CarryPhase.waitingForGap);
      expect(t.linkAt, at(14, 21).toUtc());
      expect([t.forwardDbm, t.reverseDbm], [-97, -104]);
      expect(t.pings, 0, reason: 'the link check is not one of the gap pings');
      expect(carryHeadline(t), 'Waiting for the gap');
    });

    test('answered pings while waiting keep waiting', () {
      final t = linked().pingAnswered(at(14, 22)).pingAnswered(at(14, 23));
      expect(t.phase, CarryPhase.waitingForGap);
      expect(t.pings, 2);
      expect(t.lastAnswerAt, at(14, 23).toUtc());
      expect(t.linkAt, at(14, 21).toUtc(), reason: 'the first answer stays the link check');
      expect([t.forwardDbm, t.reverseDbm], [-97, -104]);
      expect(t.gapAt, isNull);
    });

    test('only a ping that goes unanswered confirms the gap', () {
      final t = linked().pingAnswered(at(14, 22)).pingMissed(at(14, 32), CarryGapSign.noAnswer);
      expect(t.phase, CarryPhase.readyToSend);
      expect(t.gapAt, at(14, 32).toUtc());
      expect(t.gapSign, CarryGapSign.noAnswer);
      expect(t.pings, 2);
      expect(carryHeadline(t), 'Sending the test message');
    });

    test('the radio no longer hearing the contact also confirms the gap, and is told apart', () {
      final t = linked().pingMissed(at(14, 32), CarryGapSign.notHeard);
      expect(t.phase, CarryPhase.readyToSend);
      expect(t.gapSign, CarryGapSign.notHeard);
    });

    test('the gap time does not move once confirmed', () {
      final t = gapped();
      expect(identical(t.pingMissed(at(14, 40), CarryGapSign.noAnswer), t), isTrue);
      expect(identical(t.pingAnswered(at(14, 40)), t), isTrue);
    });

    test('the message cannot be sent before the gap is confirmed', () {
      for (final t in [fresh(), linked()]) {
        expect(identical(t.sent(clientMsgId: 1, text: 'x', now: at(14, 30)), t), isTrue);
      }
    });

    test('sending moves to watching, and cannot happen twice', () {
      final t = sent();
      expect(t.phase, CarryPhase.watching);
      expect(t.outcome, CarryOutcome.waiting);
      expect([t.clientMsgId, t.text], [77, 'Carry test 14:32']);
      expect(identical(t.sent(clientMsgId: 78, text: 'again', now: at(14, 33)), t), isTrue);
    });
  });

  group('the test message', () {
    test('is generic words and the local time, and never names the app', () {
      expect(carryTestText(at(14, 32)), 'Carry test 14:32');
      expect(carryTestText(at(4, 5)), 'Carry test 04:05');
      expect(carryTestText(at(14, 32).toUtc()), 'Carry test 14:32', reason: 'always shown in local time');
      expect(carryTestText(at(9, 0)).toLowerCase(), isNot(contains('ghost')));
    });

    test('fits one message', () {
      expect(carryTestText(at(23, 59)).length, lessThanOrEqualTo(20));
    });
  });

  group('watching the message', () {
    test('nothing is read before the message is sent', () {
      final t = gapped();
      expect(identical(t.observed(msg(state: MsgState.delivered), at(14, 40)), t), isTrue);
    });

    test('a missing message changes nothing', () {
      final t = sent();
      expect(identical(t.observed(null, at(14, 40)), t), isTrue);
    });

    test('an incoming message is never taken for the test message', () {
      final t = sent();
      expect(identical(t.observed(msg(outgoing: false, state: MsgState.delivered), at(14, 40)), t), isTrue);
    });

    test('a message still on the phone changes nothing', () {
      final t = sent();
      expect(identical(t.observed(msg(state: MsgState.pending), at(14, 33)), t), isTrue);
      expect(t.held, isFalse);
    });

    test('held by the radio is recorded from the step the message logged', () {
      final t = sent().observed(
        msg(held: true, journey: [JourneyStep(JourneyKind.heldByRadio, at(14, 32, 2))]),
        at(14, 35),
      );
      expect(t.held, isTrue);
      expect(t.heldAt, at(14, 32, 2).toUtc(), reason: 'the step time, not the time it was read');
      expect(t.phase, CarryPhase.watching);
    });

    test('held without a logged step is recorded at the time it was read', () {
      final t = sent().observed(msg(held: true), at(14, 35));
      expect(t.heldAt, at(14, 35).toUtc());
    });

    test('accepted without holding is recorded as not held', () {
      final t = sent().observed(msg(journey: [JourneyStep(JourneyKind.accepted, at(14, 32, 2))]), at(14, 35));
      expect(t.held, isFalse);
      expect(t.acceptedAt, at(14, 32, 2).toUtc());
      expect(t.outcome, CarryOutcome.waiting);
    });

    test('reading the same state twice changes nothing', () {
      final m = msg(held: true, journey: [JourneyStep(JourneyKind.heldByRadio, at(14, 32, 2))]);
      final t = sent().observed(m, at(14, 35));
      expect(identical(t.observed(m, at(14, 36)), t), isTrue);
    });

    test('once held, a later read without the flag does not forget it', () {
      final t = sent().observed(msg(held: true), at(14, 35)).observed(msg(), at(14, 36));
      expect(t.heldAt, at(14, 35).toUtc());
    });

    test('delivery takes its time from the logged step, even when read much later', () {
      final t = sent().observed(
        msg(
          state: MsgState.delivered,
          held: true,
          journey: [
            JourneyStep(JourneyKind.heldByRadio, at(14, 32, 2)),
            JourneyStep(JourneyKind.delivered, at(14, 44)),
          ],
        ),
        at(18, 0),
      );
      expect(t.phase, CarryPhase.done);
      expect(t.deliveredAt, at(14, 44).toUtc());
      expect(t.heldAt, at(14, 32, 2).toUtc(), reason: 'held is learned from the log even if never seen live');
      expect(t.gap, const Duration(minutes: 12));
    });

    test('delivery without a logged step is recorded at the time it was read', () {
      final t = sent().observed(msg(state: MsgState.delivered), at(14, 50));
      expect(t.deliveredAt, at(14, 50).toUtc());
    });

    test('a refused message ends the test as not sent, with the radio\'s reason', () {
      final t = sent().observed(
        msg(state: MsgState.failed, error: 'queue full', journey: [JourneyStep(JourneyKind.failed, at(14, 33))]),
        at(14, 33),
      );
      expect(t.finished, isTrue);
      expect(t.outcome, CarryOutcome.notSent);
      expect(t.problem, 'Your radio refused the message: queue full');
      expect(sent().observed(msg(state: MsgState.failed), at(14, 33)).problem, 'Your radio refused the message.');
    });

    test('cancelling the send in the chat ends the test as not sent', () {
      final t = sent().observed(
        msg(
          state: MsgState.failed,
          error: 'Cancelled before it was passed on',
          journey: [JourneyStep(JourneyKind.heldByRadio, at(14, 33)), JourneyStep(JourneyKind.cancelled, at(14, 34))],
        ),
        at(14, 34),
      );
      expect(t.outcome, CarryOutcome.notSent);
      expect(t.problem, 'Sending was cancelled.');
    });

    test('a finished test ignores later reads', () {
      final t = sent().observed(msg(state: MsgState.delivered), at(14, 50));
      expect(identical(t.observed(msg(state: MsgState.failed, error: 'x'), at(15, 0)), t), isTrue);
    });
  });

  group('outcome', () {
    CarryTest delivered(DateTime when, {bool held = false}) => sent().observed(
      msg(
        state: MsgState.delivered,
        journey: [
          JourneyStep(held ? JourneyKind.heldByRadio : JourneyKind.accepted, at(14, 32, 2)),
          JourneyStep(JourneyKind.delivered, when),
        ],
      ),
      when,
    );

    test('delivered later, held by the radio: carried, with the gap from the first unanswered ping', () {
      final t = delivered(at(14, 44), held: true);
      expect(t.outcome, CarryOutcome.carried);
      expect(t.gap, const Duration(minutes: 12));
      expect(carryHeadline(t), 'Carried across a 12 min gap');
      final lines = carryLines(t, now: at(15, 0));
      expect(lines.first, 'Sent at 14:32 while Sam did not answer, delivered at 14:44.');
      expect(lines, contains('12 min passed between the first unanswered ping and the delivery.'));
      expect(lines, contains('Gap confirmed at 14:32: a ping to Sam got no answer.'));
      expect(lines, contains('Your radio reported that it was keeping the message until it heard Sam.'));
    });

    test('delivered later, not reported held: still carried, and says the radio did not report keeping it', () {
      final t = delivered(at(14, 44));
      expect(t.outcome, CarryOutcome.carried);
      expect(t.held, isFalse);
      final text = carryLines(t, now: at(15, 0)).join('\n');
      expect(text, contains('Your radio did not report keeping the message.'));
      expect(text, contains('The app cannot tell where the message waited.'));
      expect(text, isNot(contains('reported that it was keeping')));
    });

    test('delivered right away and not held: there was no gap', () {
      final t = delivered(at(14, 32, 20));
      expect(t.outcome, CarryOutcome.noGap);
      expect(carryHeadline(t), 'Delivered, but there was no gap');
      expect(carryLines(t).first, 'A ping to Sam went unanswered, but the message was delivered 19 s after sending.');
    });

    test('the right-away limit is exact', () {
      expect(delivered(at(14, 32, 1).add(kCarryRightAway - const Duration(seconds: 1))).outcome, CarryOutcome.noGap);
      expect(delivered(at(14, 32, 1).add(kCarryRightAway)).outcome, CarryOutcome.carried);
    });

    test('delivered quickly but reported held: carried, because the radio did wait', () {
      final t = delivered(at(14, 32, 20), held: true);
      expect(t.outcome, CarryOutcome.carried);
      expect(carryHeadline(t), 'Carried across a 20 s gap');
    });

    test('not delivered yet: waiting, with how long so far and what the radio reported', () {
      final held = sent().observed(msg(held: true), at(14, 33));
      expect(carryHeadline(held), 'Not delivered yet');
      final lines = carryLines(held, now: at(14, 50));
      expect(lines.first, 'Sent at 14:32 while Sam did not answer.');
      expect(lines, contains('18 min since the first unanswered ping.'));
      expect(lines, contains('Your radio reports that it is keeping the message until it hears Sam.'));
      expect(held.outOfReachFor(at(14, 50)), const Duration(minutes: 18));
      expect(held.gap, isNull, reason: 'no gap length until it is delivered');

      final accepted = sent().observed(msg(journey: [JourneyStep(JourneyKind.accepted, at(14, 33))]), at(14, 33));
      expect(
        carryLines(accepted, now: at(14, 50)),
        contains('Your radio sent it to the mesh and has no confirmation yet. It did not report keeping it.'),
      );
      expect(
        carryLines(sent(), now: at(14, 50)),
        contains('Your radio has not taken the message yet. It is sent by itself once a radio is connected.'),
      );
    });

    test('without a clock the waiting lines leave the running time out', () {
      expect(carryLines(sent()).join(), isNot(contains('since the first unanswered ping')));
    });

    test('cancelled before sending', () {
      final t = linked().stopped(at(14, 25));
      expect(t.finished, isTrue);
      expect(t.outcome, CarryOutcome.cancelled);
      expect(carryHeadline(t), 'Cancelled');
      expect(carryLines(t), ['Cancelled at 14:25.', 'No test message was sent.']);
    });

    test('cancelled while waiting for the delivery says the message itself is not cancelled', () {
      final t = sent().stopped(at(15, 0));
      expect(t.outcome, CarryOutcome.cancelled);
      final text = carryLines(t).join('\n');
      expect(text, contains('sent at 14:32 and no delivery was seen'));
      expect(text, contains('The message itself is not cancelled.'));
      expect(identical(t.observed(msg(state: MsgState.delivered), at(15, 5)), t), isTrue);
    });

    test('a finished test cannot be cancelled', () {
      final t = delivered(at(14, 44));
      expect(identical(t.stopped(at(15, 0)), t), isTrue);
    });

    test('not sent: says nothing was proven', () {
      final t = sent().observed(msg(state: MsgState.failed, error: 'queue full'), at(14, 33));
      expect(carryHeadline(t), 'Not sent');
      expect(carryLines(t).first, 'Your radio refused the message: queue full');
      expect(carryLines(t).last, 'Nothing was proven either way. Start a new test to try again.');
    });

    test('the gap is never negative, even if the clocks disagree', () {
      final t = sent().observed(msg(state: MsgState.delivered), at(14, 0));
      expect(t.gap, Duration.zero);
    });

    test('no outcome ever claims a relay carried the message', () {
      final all = [
        fresh(),
        linked(),
        gapped(),
        sent(),
        delivered(at(14, 44)),
        delivered(at(14, 44), held: true),
        delivered(at(14, 32, 5)),
        sent().stopped(at(15, 0)),
      ];
      for (final t in all) {
        final text = '${carryHeadline(t)}\n${carryLines(t, now: at(16, 0)).join('\n')}'.toLowerCase();
        expect(text, isNot(contains('relay')));
        expect(text, isNot(contains('another radio carried')));
        expect(text, isNot(contains('—')));
      }
      expect(
        carryLines(delivered(at(14, 44))).last,
        'A ping checks the direct link between the two radios only. The app cannot tell which radios passed '
        'the message on.',
      );
    });
  });

  test('durations read as plain words', () {
    expect(carryDuration(const Duration(seconds: 45)), '45 s');
    expect(carryDuration(const Duration(seconds: 89)), '89 s');
    expect(carryDuration(const Duration(seconds: 90)), '1 min');
    expect(carryDuration(const Duration(minutes: 12, seconds: 40)), '12 min');
    expect(carryDuration(const Duration(minutes: 89)), '89 min');
    expect(carryDuration(const Duration(minutes: 90)), '1 h 30 min');
    expect(carryDuration(const Duration(hours: 3)), '3 h');
    expect(carryDuration(const Duration(hours: 26, minutes: 5)), '26 h 5 min');
    expect(carryDuration(const Duration(seconds: -5)), '0 s');
  });

  group('the checklist', () {
    List<CarryStepState> states(CarryTest t) => [for (final s in carrySteps(t)) s.state];
    const done = CarryStepState.done, cur = CarryStepState.current, todo = CarryStepState.todo;
    const skipped = CarryStepState.skipped;

    test('has five steps and exactly one current step until the test ends', () {
      expect(states(fresh()), [cur, todo, todo, todo, todo]);
      expect(states(linked()), [done, cur, todo, todo, todo]);
      expect(states(gapped()), [done, done, cur, todo, todo]);
      expect(states(sent()), [done, done, done, cur, todo]);
      expect(states(sent().observed(msg(state: MsgState.delivered), at(14, 44))), [done, done, done, done, done]);
    });

    test('a cancelled test shows the steps it never reached', () {
      expect(states(linked().stopped(at(14, 25))), [done, skipped, skipped, skipped, done]);
      expect(states(sent().stopped(at(15, 0))), [done, done, done, skipped, done]);
    });

    test('a refused message leaves the send step not reached, with the reason', () {
      final t = sent().observed(msg(state: MsgState.failed, error: 'queue full'), at(14, 33));
      expect(states(t), [done, done, skipped, skipped, done]);
      expect(carrySteps(t)[2].detail, 'Your radio refused the message: queue full');
    });

    test('every state has a word, so it is never shown by an icon alone', () {
      expect(
        {for (final s in CarryStepState.values) CarryStep('x', s).stateWord},
        {'Done', 'Now', 'To do', 'Not reached'},
      );
    });

    test('details say what was measured', () {
      final t = sent().observed(msg(held: true), at(14, 33)).observed(msg(state: MsgState.delivered), at(14, 44));
      final details = [for (final s in carrySteps(t)) s.detail];
      expect(details, [
        'Sam answered a ping at 14:21.',
        'A ping got no answer at 14:32.',
        '"Carry test 14:32" sent at 14:32. Your radio reported keeping it.',
        'Delivered at 14:44.',
        'Carried across a 12 min gap',
      ]);
      expect(
        carrySteps(linked().pingMissed(at(14, 32), CarryGapSign.notHeard))[1].detail,
        'Your radio stopped hearing Sam at 14:32.',
      );
    });
  });

  group('saved with the field tests', () {
    test('round-trips at every step', () {
      final all = [
        fresh(),
        linked(),
        linked().pingAnswered(at(14, 22)),
        gapped(),
        sent(),
        sent().observed(msg(held: true), at(14, 33)),
        sent().observed(msg(state: MsgState.delivered), at(14, 44)),
        sent().observed(msg(state: MsgState.failed, error: 'queue full'), at(14, 33)),
        sent().stopped(at(15, 0)),
      ];
      for (final t in all) {
        final back = CarryTest.fromSample(t.toSample())!;
        expect(back.toSample(), t.toSample());
        expect(back.phase, t.phase);
        expect(back.outcome, t.outcome);
        expect(back.peer, sam);
      }
    });

    test('the sample reads without the app: outcome, result line and details', () {
      final s = sent().observed(msg(held: true), at(14, 33)).observed(msg(state: MsgState.delivered), at(14, 44));
      final j = s.toSample();
      expect(j['kind'], kCarrySampleKind);
      expect(j['peer'], 'cafe0002');
      expect(j['outcome'], 'carried');
      expect(j['heldByRadio'], isTrue);
      expect(j['gapSeconds'], 720);
      expect(j['result'], 'Carried across a 12 min gap');
      expect(j['details'], isA<List<String>>());
      expect(j['at'], at(14, 44).toUtc().toIso8601String(), reason: 'the list sorts and dates by the last change');
    });

    test('an ordinary sample is not a carry test', () {
      expect(CarryTest.fromSample({'at': '2026-11-11T12:00:00.000Z', 'tx': 1}), isNull);
    });

    test('a damaged carry sample is refused, not crashed on', () {
      expect(CarryTest.fromSample({'kind': kCarrySampleKind}), isNull);
      expect(
        CarryTest.fromSample({'kind': kCarrySampleKind, 'peer': 'zz', 'peerName': 'Sam', 'startedAt': 'x'}),
        isNull,
      );
      final odd = CarryTest.fromSample({
        'kind': kCarrySampleKind,
        'peer': 'cafe0002',
        'peerName': 'Sam',
        'startedAt': '2026-11-20T14:20:00.000Z',
        'gapSign': 'somethingNew',
        'clientMsgId': 'seven',
        'deliveredAt': 12,
        'stoppedAt': '2026-11-20T15:00:00.000Z',
      })!;
      expect(odd.gapSign, isNull);
      expect(odd.clientMsgId, isNull);
      expect(odd.outcome, CarryOutcome.cancelled);
      expect(carryLines(odd), isNotEmpty);
      expect(carrySteps(odd), hasLength(5));
    });

    test('a report carries one test, replaced as it moves on, and exports like any other', () {
      var r = FieldReport.start(at(14, 20), name: carryReportName('Sam'));
      expect(r.name, 'Carry test with Sam');
      expect(carryTestOf(r), isNull);
      r = withCarryTest(r, linked());
      r = withCarryTest(r, sent());
      expect(r.samples, hasLength(1));
      expect(carryTestOf(r)!.phase, CarryPhase.watching);
      expect(r.updatedAt, at(14, 32, 1).toUtc());

      final back = FieldReport.parseExport(r.exportJson(appVersion: '0.1.0', now: at(15, 0)));
      expect(carryTestOf(back)!.toSample(), sent().toSample());
      expect(r.fileName, 'ghostwave-carry-test-with-sam.json');
      expect(r.countersCsv().split('\r\n'), hasLength(2), reason: 'the counters export does not break on it');
    });

    test('an unfinished test survives the store, as a restart would read it', () async {
      final dir = Directory.systemTemp.createTempSync('gw_carry');
      addTearDown(() => dir.deleteSync(recursive: true));
      final r = withCarryTest(FieldReport.start(at(14, 20), name: carryReportName('Sam')), sent());
      await FieldReportStore(dir).save([r]);
      final (back, problem) = await FieldReportStore(dir).load();
      expect(problem, ReportsProblem.none);
      final t = carryTestOf(back.single)!;
      expect(t.phase, CarryPhase.watching);
      expect([t.clientMsgId, t.gapAt], [77, at(14, 32).toUtc()]);
      // the delivery that happened meanwhile is read from the message's own log
      final done = t.observed(
        msg(state: MsgState.delivered, journey: [JourneyStep(JourneyKind.delivered, at(14, 44))]),
        at(19, 0),
      );
      expect(carryHeadline(done), 'Carried across a 12 min gap');
    });

    test('an imported test that was still running is closed, a finished one is kept as it is', () {
      final running = withCarryTest(FieldReport.start(at(14, 20), name: 'Carry test with Sam'), sent());
      final closed = closeImportedCarryTest(running, at(16, 0));
      expect(carryTestOf(closed)!.outcome, CarryOutcome.cancelled);
      expect(carryTestOf(closed)!.stoppedAt, at(16, 0).toUtc());

      final finished = withCarryTest(running, sent().observed(msg(state: MsgState.delivered), at(14, 44)));
      expect(identical(closeImportedCarryTest(finished, at(16, 0)), finished), isTrue);
      final plain = FieldReport.start(at(14, 20), name: 'Ridge road');
      expect(identical(closeImportedCarryTest(plain, at(16, 0)), plain), isTrue);
    });
  });
}
