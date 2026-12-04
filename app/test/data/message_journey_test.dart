// "Where is it?": each change to an outgoing DM is logged with its time, and
// the log reads as plain lines ending with where the message is now.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/app/mesh_controller.dart';
import 'package:ghostwave_app/src/app/providers.dart';
import 'package:ghostwave_app/src/data/message_journey.dart';
import 'package:ghostwave_app/src/data/models.dart';
import 'package:ghostwave_app/src/gen/ghostwave.pb.dart' as pb;
import 'package:ghostwave_app/src/ui/message_bubble.dart';
import 'package:ghostwave_app/src/ui/message_journey_sheet.dart';
import 'package:ghostwave_app/src/ui/theme.dart';

import '../app/mesh_controller_test.dart' show answeringNode, bob, makeContainer, settle;

void main() {
  final t0 = DateTime(2026, 12, 3, 9, 30);
  DateTime after(int s) => t0.add(Duration(seconds: s));
  ChatMessage dm({MsgState state = MsgState.pending, bool held = false, bool awaitingKey = false}) =>
      ChatMessage(peer: 1, outgoing: true, text: 'hi', at: t0, state: state, held: held, awaitingKey: awaitingKey);
  ChatMessage step(ChatMessage before, ChatMessage next, int s) =>
      next.copyWith(journey: journeyAfter(before, next, after(s)));
  List<String> titles(ChatMessage m, {bool linkUp = true}) => [
    for (final l in journeyOf(m, peer: 'Ridge', linkUp: linkUp, signal: (d) => '$d dBm')) l.title,
  ];

  test('accepted then delivered is logged with times and how long it took', () {
    var m = dm();
    m = step(m, m.copyWith(state: MsgState.sent), 1);
    expect(m.journey.single.kind, JourneyKind.accepted);
    expect(titles(m), [
      'Written on this phone',
      'Your radio sent it to the mesh',
      "Waiting for Ridge's radio to confirm",
    ]);
    m = step(m, m.copyWith(state: MsgState.delivered, rssiDbm: -92), 40);
    final lines = journeyOf(m, peer: 'Ridge', linkUp: true, signal: (d) => '$d dBm');
    expect(lines.last.mark, JourneyMark.arrived);
    expect(lines.last.at, after(40));
    expect(lines.last.detail, 'Took 40 s · Receipt heard at -92 dBm');
  });

  test('a held DM says what it waits for; cancelling is its own step', () {
    var m = dm();
    m = step(m, m.copyWith(state: MsgState.sent, held: true), 1);
    expect(titles(m).last, 'Waiting for your radio to hear Ridge');
    m = step(m, m.copyWith(state: MsgState.failed, held: false, error: 'Cancelled: not sent'), 9);
    expect(m.journey.last.kind, JourneyKind.cancelled);
    expect(titles(m).last, 'You cancelled sending');
  });

  test('refused, retried, waiting for a key, and no radio', () {
    var m = dm();
    m = step(m, m.copyWith(state: MsgState.failed, error: 'Too long'), 1);
    m = step(m, m.copyWith(state: MsgState.pending, clearError: true), 5);
    expect([for (final s in m.journey) s.kind], [JourneyKind.failed, JourneyKind.retried]);
    expect(m.journey.first.note, 'Too long');
    m = step(m, m.copyWith(awaitingKey: true), 6);
    expect(titles(m).last, "Waiting for Ridge's key");
    expect(titles(m, linkUp: false).last, 'Waiting on this phone');
  });

  test('nothing is logged when nothing changed, and the log is capped', () {
    var m = dm(state: MsgState.sent);
    expect(identical(journeyAfter(m, m.copyWith(rssiDbm: -80), after(1)), m.journey), isTrue);
    for (var i = 0; i < 20; i++) {
      m = step(m, m.copyWith(state: MsgState.failed, error: 'x'), i);
      m = step(m, m.copyWith(state: MsgState.pending, clearError: true), i);
    }
    expect(m.journey, hasLength(kMaxJourneySteps));
  });

  test('the log survives saving; old messages and unknown steps still load', () {
    var m = dm();
    m = step(m, m.copyWith(state: MsgState.failed, error: 'Too long'), 2);
    final back = ChatMessage.fromJson(m.toJson());
    expect(back.journey.single.kind, JourneyKind.failed);
    expect(back.journey.single.at, after(2));
    expect(back.journey.single.note, 'Too long');
    expect(dm().toJson().containsKey('jrn'), isFalse);
    final j = m.toJson()
      ..['jrn'] = [
        ['from_a_newer_app', 5],
        ['delivered', 7],
        'junk',
      ];
    expect(ChatMessage.fromJson(j).journey.single.kind, JourneyKind.delivered);
    // saved before steps were recorded: the state is still explained
    expect(titles(dm(state: MsgState.delivered)), ['Written on this phone', "Delivered: Ridge's radio confirmed it"]);
    expect(titles(dm(state: MsgState.sent, held: true)).last, 'Waiting for your radio to hear Ridge');
  });

  test('an incoming message says how it got here', () {
    final m = ChatMessage(peer: 1, outgoing: false, text: 'yo', at: t0, replayed: true, rssiDbm: -70);
    final l = journeyOf(m, peer: 'Ridge', linkUp: true, signal: (d) => '$d dBm').single;
    expect(l.title, 'Your radio kept it until this app connected');
    expect(l.detail, 'Last hop heard at -70 dBm');
  });

  group('with a radio', () {
    late Directory dir;
    setUp(() async => dir = await Directory.systemTemp.createTemp('gwapp-journey.'));
    tearDown(() async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      if (dir.existsSync()) await dir.delete(recursive: true);
    });

    test('the controller logs accepted and delivered once each', () async {
      final c = await makeContainer(dir);
      addTearDown(c.dispose);
      final node = answeringNode(contacts: [pb.Contact(nodeId: bob)]);
      c.read(nodeLinkProvider).connect(node);
      await settle();
      await c.read(meshProvider.notifier).sendText(bob, 'hello');
      var m = c.read(meshProvider).messages[bob]!.single;
      expect([for (final s in m.journey) s.kind], [JourneyKind.accepted]);
      for (var i = 0; i < 2; i++) {
        node.last.send(
          pb.FromRadio(
            delivered: pb.Delivered(dest: bob, msgId: m.msgId, clientMsgId: m.clientMsgId),
          ),
        );
      }
      await settle();
      m = c.read(meshProvider).messages[bob]!.single;
      expect([for (final s in m.journey) s.kind], [JourneyKind.accepted, JourneyKind.delivered]);
    });
  });

  testWidgets('the message menu opens the timeline', (tester) async {
    var opened = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildGhostWaveTheme(),
        home: Scaffold(
          body: MessageBubble(
            outgoing: true,
            text: 'hi there',
            at: t0,
            state: MsgState.sent,
            onDelete: () {},
            onJourney: () => opened++,
          ),
        ),
      ),
    );
    await tester.longPress(find.text('hi there'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Where is it?'));
    await tester.pumpAndSettle();
    expect(opened, 1);

    var m = dm();
    m = step(m, m.copyWith(state: MsgState.sent), 1);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildGhostWaveTheme(),
        home: Scaffold(
          body: MessageJourneySheet(
            lines: journeyOf(m, peer: 'Ridge', linkUp: true, signal: (d) => '$d dBm'),
            outgoing: true,
          ),
        ),
      ),
    );
    expect(find.text('Where is it?'), findsOneWidget);
    expect(find.text('Your radio sent it to the mesh'), findsOneWidget);
    expect(find.textContaining('09:30:01'), findsOneWidget, reason: 'the date is added on other days');
    expect(find.bySemanticsLabel(RegExp(r"^Now: Waiting for Ridge's radio to confirm")), findsOneWidget);
  });
}
