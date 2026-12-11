// Mesh health: counted only from what the app keeps, and the verdict's reasons.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/app/mesh_controller.dart';
import 'package:ghostwave_app/src/data/mesh_health.dart';
import 'package:ghostwave_app/src/data/models.dart';
import 'package:ghostwave_app/src/data/node_journal.dart';
import 'package:ghostwave_app/src/ui/mesh_health_screen.dart';

final now = DateTime(2026, 12, 11, 12);

ChatMessage _dm(MsgState s, Duration ago) =>
    ChatMessage(peer: 1, outgoing: true, text: 'x', at: now.subtract(ago), state: s);

JournalEntry _heard(int id, Duration ago) =>
    JournalEntry(nodeId: id, firstHeard: now.subtract(const Duration(days: 3)), lastHeard: now.subtract(ago));

MeshHealth _health({
  List<ChatMessage> dms = const [],
  List<JournalEntry> heard = const [],
  List<Neighbor> neighbors = const [],
  List<ChannelMessage> channel = const [],
}) => MeshHealth.of(
  now: now,
  messages: {1: dms},
  channelMessages: {'base': channel},
  journal: NodeJournal(entries: {for (final e in heard) e.nodeId: e}),
  neighbors: {for (final n in neighbors) n.nodeId: n},
);

void main() {
  test('nothing heard or sent: not enough to go on', () {
    expect(_health().verdict.$1, HealthVerdict.unknown);
  });

  test('counts nodes by when they were last heard, and direct nodes by fresh beacons', () {
    final h = _health(
      heard: [
        _heard(1, const Duration(minutes: 10)),
        _heard(2, const Duration(hours: 5)),
        _heard(3, const Duration(days: 2)),
      ],
      neighbors: [
        Neighbor(nodeId: 1, lastSeen: now.subtract(const Duration(minutes: 5)), rssiDbm: -95),
        Neighbor(nodeId: 4, lastSeen: now.subtract(const Duration(minutes: 20)), rssiDbm: -118),
        Neighbor(nodeId: 5, lastSeen: now.subtract(const Duration(hours: 2)), rssiDbm: -80), // stale
        Neighbor(nodeId: 6, lastSeen: now.subtract(const Duration(minutes: 1))), // no signal reported
      ],
    );
    expect((h.heardLastHour, h.heardLastDay, h.known), (1, 2, 3));
    expect(h.directNow, 3);
    expect(h.direct.map((d) => d.nodeId), [1, 4], reason: 'strongest first, only with a signal');
    expect(h.weakCount, 1);
  });

  test('delivery counts only finished direct messages in the window', () {
    final h = _health(
      heard: [_heard(1, const Duration(minutes: 1))],
      dms: [
        _dm(MsgState.delivered, const Duration(hours: 1)),
        _dm(MsgState.failed, const Duration(hours: 2)),
        _dm(MsgState.pending, const Duration(minutes: 1)),
        _dm(MsgState.delivered, const Duration(days: 3)),
      ],
    );
    expect(h.day, (delivered: 1, failed: 1));
    expect(h.week, (delivered: 2, failed: 1));
    expect(MeshHealth.rate(h.day), 0.5);
  });

  test('verdicts and the reason given', () {
    final heard = [_heard(1, const Duration(minutes: 5))];
    List<ChatMessage> mix(int ok, int bad) => [
      for (var i = 0; i < ok; i++) _dm(MsgState.delivered, const Duration(hours: 1)),
      for (var i = 0; i < bad; i++) _dm(MsgState.failed, const Duration(hours: 1)),
    ];
    expect(_health(heard: heard, dms: mix(1, 3)).verdict.$1, HealthVerdict.poor);
    expect(_health(heard: heard, dms: mix(3, 1)).verdict.$1, HealthVerdict.fair);
    expect(_health(heard: heard, dms: mix(9, 1)).verdict.$1, HealthVerdict.good);
    expect(_health(heard: [_heard(1, const Duration(hours: 3))]).verdict.$2, contains('last hour'));
    final weak = _health(
      heard: heard,
      neighbors: [
        Neighbor(nodeId: 1, lastSeen: now, rssiDbm: -120),
        Neighbor(nodeId: 2, lastSeen: now, rssiDbm: -121),
      ],
    );
    expect(weak.verdict.$1, HealthVerdict.fair);
    expect(weak.verdict.$2, contains('weak'));
  });

  testWidgets('the screen shows the verdict in words', (tester) async {
    final c = ProviderContainer(overrides: [clockProvider.overrideWithValue(() => now)]);
    addTearDown(c.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: MeshHealthScreen()),
      ),
    );
    await tester.pump();
    expect(find.text('Not enough to go on'), findsOneWidget);
    expect(find.text('Heard in the last hour'), findsOneWidget);
  });
}
