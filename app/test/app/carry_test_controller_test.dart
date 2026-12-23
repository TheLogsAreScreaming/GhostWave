// Carry test against a fake node: the link has to answer first, only an
// unanswered ping confirms the gap, the test message is sent then and not
// before, and the saved test fills in its result from the delivery, also
// after the app restarts.
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/app/carry_test_controller.dart';
import 'package:ghostwave_app/src/app/field_reports_controller.dart';
import 'package:ghostwave_app/src/app/mesh_controller.dart';
import 'package:ghostwave_app/src/app/providers.dart';
import 'package:ghostwave_app/src/data/carry_test.dart';
import 'package:ghostwave_app/src/data/field_reports.dart';
import 'package:ghostwave_app/src/data/mesh_store.dart';
import 'package:ghostwave_app/src/data/models.dart';
import 'package:ghostwave_app/src/gen/ghostwave.pb.dart' as pb;
import 'package:shared_preferences/shared_preferences.dart';

import '../link/fake_node.dart';
import '../support/history_keys.dart';
import 'mesh_controller_test.dart' show settle;

const int sam = 0xCAFE0002;

int _fakeMsgIds = 0;

/// A node with one contact, Sam, that answers pings and holds DMs as told.
class CarryNode {
  CarryNode({int minor = 15}) {
    node.protocolMinor = minor;
    node.onRequest.listen((e) {
      final (c, r) = e;
      final id = r.reqId;
      switch (r.whichRequest()) {
        case pb.ToRadio_Request.listContacts:
          c.send(
            pb.FromRadio(
              reqId: id,
              contact: pb.Contact(nodeId: sam, name: 'Sam'.codeUnits, pinned: true),
            ),
          );
          c.send(pb.FromRadio(reqId: id, contactsEnd: pb.ContactsEnd(count: 1)));
        case pb.ToRadio_Request.linkPing:
          if (!heard) {
            c.send(
              pb.FromRadio(
                reqId: id,
                error: pb.Error(code: pb.Error_Code.NOT_FOUND, detail: 'not heard directly'),
              ),
            );
            return;
          }
          c
            ..send(pb.FromRadio(reqId: id, ok: pb.Ok()))
            ..send(
              pb.FromRadio(
                linkPingResult: answers
                    ? pb.LinkPingResult(nodeId: sam, answered: true, forwardRssiDbm: -97, reverseRssiDbm: -104)
                    : pb.LinkPingResult(nodeId: sam),
              ),
            );
        case pb.ToRadio_Request.sendText:
          c.send(
            pb.FromRadio(
              reqId: id,
              sendQueued: pb.SendQueued(
                dest: r.sendText.dest,
                msgId: 0x5000 + ++_fakeMsgIds,
                clientMsgId: r.sendText.clientMsgId,
                held: holds,
              ),
            ),
          );
        default:
          break;
      }
    });
  }

  final FakeNode node = FakeNode();

  /// Whether Sam answers a ping.
  bool answers = true;

  /// Whether the node hears Sam directly at all (else pings are refused).
  bool heard = true;

  /// Whether the node reports holding a DM.
  bool holds = true;

  int get pings => node.requests.where((r) => r.hasLinkPing()).length;

  List<pb.SendText> get texts => [
    for (final r in node.requests)
      if (r.hasSendText()) r.sendText,
  ];
}

void main() {
  late Directory dir;
  late DateTime now;
  final open = <ProviderContainer>[];

  Future<ProviderContainer> container() async {
    final prefs = await SharedPreferences.getInstance();
    final c = ProviderContainer(
      overrides: [
        sharedPrefsProvider.overrideWithValue(prefs),
        meshStoreProvider.overrideWithValue(MeshStore(dir, testHistoryKeys)),
        fieldReportStoreProvider.overrideWithValue(FieldReportStore(Directory('${dir.path}/reports'))),
        clockProvider.overrideWithValue(() => now),
      ],
    );
    c.listen(meshProvider, (_, _) {});
    c.listen(fieldReportsProvider, (_, _) {});
    c.listen(carryTestProvider, (_, _) {});
    open.add(c);
    await settle();
    return c;
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('gwapp-carry.');
    SharedPreferences.setMockInitialValues({});
    now = DateTime(2026, 11, 20, 14, 20);
  });
  tearDown(() async {
    for (final c in open) {
      c.dispose();
    }
    open.clear();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    if (dir.existsSync()) await dir.delete(recursive: true);
  });

  CarryTest testOf(ProviderContainer c, String id) => carryTestOf(c.read(fieldReportsProvider).byId(id)!)!;
  CarryTestController ctl(ProviderContainer c) => c.read(carryTestProvider.notifier);
  void wait(Duration d) => now = now.add(d);

  /// Starts a test and takes it to "waiting for the gap".
  Future<String> linked(ProviderContainer c, CarryNode n) async {
    c.read(nodeLinkProvider).connect(n.node);
    await settle();
    final id = ctl(c).start(sam)!;
    await settle();
    expect(testOf(c, id).phase, CarryPhase.waitingForGap);
    return id;
  }

  void deliver(ProviderContainer c, CarryNode n) {
    final m = c.read(meshProvider).messages[sam]!.single;
    n.node.last.send(
      pb.FromRadio(
        delivered: pb.Delivered(dest: sam, msgId: m.msgId, clientMsgId: m.clientMsgId),
      ),
    );
  }

  test('link answers, a ping goes unanswered, the message is held, then delivered: carried', () async {
    final c = await container();
    final n = CarryNode();
    final id = await linked(c, n);
    var t = testOf(c, id);
    expect([t.forwardDbm, t.reverseDbm, t.peerName], [-97, -104, 'Sam']);
    expect(c.read(fieldReportsProvider).byId(id)!.name, 'Carry test with Sam');
    expect(n.texts, isEmpty, reason: 'nothing is sent while the contact still answers');

    // "It's out of reach now" while Sam still answers: no gap, nothing sent
    wait(const Duration(minutes: 1));
    await ctl(c).pingNow(id);
    await settle();
    t = testOf(c, id);
    expect([t.phase, t.pings, t.gapAt], [CarryPhase.waitingForGap, 1, null]);
    expect(n.texts, isEmpty);

    n.answers = false;
    wait(const Duration(minutes: 11));
    await ctl(c).pingNow(id);
    await settle();
    t = testOf(c, id);
    expect(t.phase, CarryPhase.watching);
    expect(t.gapAt, DateTime(2026, 11, 20, 14, 32).toUtc());
    expect(t.gapSign, CarryGapSign.noAnswer);
    expect(String.fromCharCodes(n.texts.single.text), 'Carry test 14:32');
    expect(n.texts.single.dest, sam);
    expect(t.held, isTrue, reason: 'the node said it keeps the message');
    expect(t.outcome, CarryOutcome.waiting);
    final pingsAtGap = n.pings;

    wait(const Duration(minutes: 12));
    deliver(c, n);
    await settle();
    t = testOf(c, id);
    expect(t.outcome, CarryOutcome.carried);
    expect(t.gap, const Duration(minutes: 12));
    expect(carryHeadline(t), 'Carried across a 12 min gap');
    expect(n.pings, pingsAtGap, reason: 'no pings once the gap is confirmed');
    expect(n.texts, hasLength(1));
    expect(c.read(fieldReportsProvider).byId(id)!.samples.single['outcome'], 'carried');
  });

  test('the first ping going unanswered does not start the test', () async {
    final c = await container();
    final n = CarryNode()..answers = false;
    c.read(nodeLinkProvider).connect(n.node);
    await settle();
    final id = ctl(c).start(sam)!;
    await settle();
    expect(testOf(c, id).phase, CarryPhase.checkingLink);
    expect(c.read(carryTestProvider).error, startsWith('No answer from Sam.'));
    expect(n.texts, isEmpty);
    expect(n.pings, 1, reason: 'it waits for "Ping again" rather than pinging on its own');

    n.answers = true;
    await ctl(c).pingNow(id);
    await settle();
    expect(testOf(c, id).phase, CarryPhase.waitingForGap);
    expect(c.read(carryTestProvider).error, isNull);
  });

  test('a contact the radio does not hear directly cannot start a test', () async {
    final c = await container();
    final n = CarryNode()..heard = false;
    c.read(nodeLinkProvider).connect(n.node);
    await settle();
    final id = ctl(c).start(sam)!;
    await settle();
    expect(testOf(c, id).phase, CarryPhase.checkingLink);
    expect(c.read(carryTestProvider).error, startsWith('Your radio does not hear Sam directly.'));
    expect(n.texts, isEmpty);
  });

  test('the radio refusing a ping after the link worked confirms the gap as "no longer heard"', () async {
    final c = await container();
    final n = CarryNode();
    final id = await linked(c, n);
    n.heard = false;
    wait(const Duration(minutes: 6));
    await ctl(c).pingNow(id);
    await settle();
    final t = testOf(c, id);
    expect(t.phase, CarryPhase.watching);
    expect(t.gapSign, CarryGapSign.notHeard);
    expect(n.texts, hasLength(1));
  });

  test('delivered at once and not held: there was no gap', () async {
    final c = await container();
    final n = CarryNode()..holds = false;
    final id = await linked(c, n);
    n.answers = false;
    wait(const Duration(minutes: 1));
    await ctl(c).pingNow(id);
    await settle();
    expect(testOf(c, id).held, isFalse);
    wait(const Duration(seconds: 8));
    deliver(c, n);
    await settle();
    expect(testOf(c, id).outcome, CarryOutcome.noGap);
    expect(carryHeadline(testOf(c, id)), 'Delivered, but there was no gap');
  });

  test('not held but delivered much later: carried, and says the radio did not report keeping it', () async {
    final c = await container();
    final n = CarryNode()..holds = false;
    final id = await linked(c, n);
    n.answers = false;
    await ctl(c).pingNow(id);
    await settle();
    wait(const Duration(minutes: 3));
    deliver(c, n);
    await settle();
    final t = testOf(c, id);
    expect(t.outcome, CarryOutcome.carried);
    expect(carryLines(t).join('\n'), contains('Your radio did not report keeping the message.'));
  });

  test('a waiting test survives an app restart and reads the delivery afterwards', () async {
    final n = CarryNode();
    var c = await container();
    final id = await linked(c, n);
    n.answers = false;
    wait(const Duration(minutes: 5));
    await ctl(c).pingNow(id);
    await settle();
    expect(testOf(c, id).phase, CarryPhase.watching);
    await c.read(fieldReportStoreProvider)!.idle;
    await c.read(meshStoreProvider)!.idle;
    c.dispose();
    open.remove(c);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    // the app starts again; the radio comes back later
    wait(const Duration(minutes: 30));
    c = await container();
    final n2 = CarryNode();
    c.read(nodeLinkProvider).connect(n2.node);
    await settle();
    var t = testOf(c, id);
    expect(t.phase, CarryPhase.watching, reason: 'read back from disk');
    expect(t.held, isTrue);
    ctl(c).resume(id);
    await settle();
    expect(n2.pings, 0, reason: 'a test that already sent its message never pings again');
    expect(n2.texts, isEmpty, reason: 'and never sends it twice');

    wait(const Duration(minutes: 10));
    deliver(c, n2);
    await settle();
    t = testOf(c, id);
    expect(t.outcome, CarryOutcome.carried);
    expect(t.gap, const Duration(minutes: 40));
  });

  test('a test that was still waiting for the gap picks up pinging after a restart', () async {
    final n = CarryNode();
    var c = await container();
    final id = await linked(c, n);
    await c.read(fieldReportStoreProvider)!.idle;
    c.dispose();
    open.remove(c);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    c = await container();
    final n2 = CarryNode()..answers = false;
    c.read(nodeLinkProvider).connect(n2.node);
    await settle();
    expect(n2.pings, 0, reason: 'nothing transmits until the test is opened again');
    ctl(c).resume(id);
    await settle();
    expect(n2.pings, 1);
    expect(testOf(c, id).phase, CarryPhase.watching);
    expect(n2.texts, hasLength(1));
  });

  test('cancel stops the test; a later delivery does not change it, and the message stays', () async {
    final c = await container();
    final n = CarryNode();
    final id = await linked(c, n);
    n.answers = false;
    await ctl(c).pingNow(id);
    await settle();
    wait(const Duration(minutes: 2));
    ctl(c).cancel(id);
    expect(testOf(c, id).outcome, CarryOutcome.cancelled);
    expect(c.read(carryTestProvider).activeId, isNull);
    deliver(c, n);
    await settle();
    expect(testOf(c, id).outcome, CarryOutcome.cancelled);
    expect(c.read(meshProvider).messages[sam]!.single.state, MsgState.delivered);
  });

  test('cancel while waiting for the gap stops the pings', () async {
    final c = await container();
    final n = CarryNode();
    final id = await linked(c, n);
    ctl(c).cancel(id);
    final before = n.pings;
    await ctl(c).pingNow(id);
    await settle();
    expect(n.pings, before);
    expect(testOf(c, id).outcome, CarryOutcome.cancelled);
    expect(n.texts, isEmpty);
  });

  test('a radio that cannot ping is never asked, and no test is saved', () async {
    final c = await container();
    final n = CarryNode(minor: 8);
    c.read(nodeLinkProvider).connect(n.node);
    await settle();
    expect(ctl(c).start(sam), isNull);
    expect(c.read(carryTestProvider).error, startsWith('This radio cannot ping from the app'));
    expect(c.read(fieldReportsProvider).reports, isEmpty);
    expect(n.pings, 0);
  });

  test('without a radio connected the test does not start', () async {
    final c = await container();
    expect(ctl(c).start(sam), isNull);
    expect(c.read(carryTestProvider).error, 'Connect to a radio first.');
    expect(c.read(fieldReportsProvider).reports, isEmpty);
  });

  test('a deleted test message leaves the test waiting, and the screen can tell', () async {
    final c = await container();
    final n = CarryNode();
    final id = await linked(c, n);
    n.answers = false;
    await ctl(c).pingNow(id);
    await settle();
    expect(ctl(c).hasMessage(testOf(c, id)), isTrue);
    c.read(meshProvider.notifier).deleteMessage(c.read(meshProvider).messages[sam]!.single);
    await settle();
    expect(testOf(c, id).outcome, CarryOutcome.waiting);
    expect(ctl(c).hasMessage(testOf(c, id)), isFalse);
  });
}
