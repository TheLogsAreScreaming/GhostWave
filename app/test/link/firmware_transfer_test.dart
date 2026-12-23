// Sending a firmware image to a radio (node protocol 1.21): the whole
// exchange, lost frames, refusals, cancelling and a dropped link.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/gen/ghostwave.pb.dart' as pb;
import 'package:ghostwave_app/src/link/firmware_transfer.dart';
import 'package:ghostwave_app/src/link/session.dart';

import '../support/updating_node.dart';

Uint8List imageOf(int n) => Uint8List.fromList([for (var i = 0; i < n; i++) (i * 31 + (i >> 8)) & 0xFF]);

Future<LinkSession> open(UpdatingNode u) async {
  final s = LinkSession(await u.node.open(), replyTimeout: const Duration(seconds: 2));
  await s.hello('test');
  return s;
}

const fast = Duration(milliseconds: 200);

void main() {
  test('sends the whole image in windows and ends with the radio accepting it', () async {
    final u = UpdatingNode();
    final s = await open(u);
    final image = imageOf(70000);
    final seen = <int>[];
    await FirmwareTransfer(s, image, version: '0.1.0-dev.23').run(
      onProgress: (sent, total) {
        expect(total, 70000);
        seen.add(sent);
      },
    );
    expect(u.accepted, image);
    expect(u.begun!.version, '0.1.0-dev.23');
    expect(u.begun!.sha512.length, 64);
    expect(seen.first, 0);
    expect(seen.last, 70000);
    expect(seen, orderedEquals([...seen]..sort()), reason: 'progress never goes back');
    // 70000 / 144 = 487 frames; nothing was sent twice
    expect(u.dataFrames, 487);
    // one window = 8 parts, and only the last of each asked for an answer
    final data = u.node.requests.where((r) => r.hasUpdateData()).toList();
    expect(data.take(8).map((r) => r.reqId != 0), [false, false, false, false, false, false, false, true]);
    expect(data.every((r) => r.updateData.data.length <= 144), isTrue);
    await s.close();
  });

  test('uses the part size and window the radio offers, within what a frame holds', () async {
    final u = UpdatingNode()
      ..maxData = 100
      ..window = 3;
    final s = await open(u);
    await FirmwareTransfer(s, imageOf(1000), version: 'v').run();
    final data = u.node.requests.where((r) => r.hasUpdateData()).toList();
    expect(data.length, 10);
    expect(data.take(3).map((r) => r.reqId != 0), [false, false, true]);
    // a radio asking for parts bigger than a frame is not obeyed
    final big = UpdatingNode()..maxData = 4000;
    final s2 = await open(big);
    await FirmwareTransfer(s2, imageOf(1000), version: 'v').run();
    expect(big.node.requests.where((r) => r.hasUpdateData()).every((r) => r.updateData.data.length <= 144), isTrue);
    expect(big.accepted, imageOf(1000));
    await s.close();
    await s2.close();
  });

  test('picks up where the radio says after frames are lost', () async {
    final u = UpdatingNode()..dropData = 3;
    final s = await open(u);
    final image = imageOf(20000);
    await FirmwareTransfer(s, image, version: 'v', ackTimeout: fast).run();
    expect(u.accepted, image, reason: 'the image is whole and in order despite the loss');
    await s.close();
  });

  test('tries a window again when its acknowledgement never comes', () async {
    final u = UpdatingNode()..swallowAcks = 2;
    final s = await open(u);
    final image = imageOf(20000);
    await FirmwareTransfer(s, image, version: 'v', ackTimeout: fast).run();
    expect(u.accepted, image);
    await s.close();
  });

  test('gives up, and cancels on the radio, when nothing gets through', () async {
    final u = UpdatingNode()..dropData = 1 << 30;
    final s = await open(u);
    await expectLater(
      FirmwareTransfer(s, imageOf(20000), version: 'v', ackTimeout: const Duration(milliseconds: 50)).run(),
      throwsA(isA<FirmwareTransferException>().having((e) => e.message, 'message', contains('stopped answering'))),
    );
    expect(u.aborts, 1);
    expect(u.accepted, isNull);
    await s.close();
  });

  test('a refusal at the start is passed on in the radio\'s words', () async {
    final u = UpdatingNode()
      ..refuseBegin = pb.Error(
        code: pb.Error_Code.SEND_FAILED,
        detail: 'the battery is too low to update: charge it first',
      );
    final s = await open(u);
    await expectLater(
      FirmwareTransfer(s, imageOf(70000), version: 'v').run(),
      throwsA(isA<FirmwareTransferException>().having((e) => e.message, 'message', contains('battery is too low'))),
    );
    expect(u.dataFrames, 0);
    final old = UpdatingNode()..refuseBegin = pb.Error(code: pb.Error_Code.UNKNOWN_REQUEST);
    final s2 = await open(old);
    await expectLater(
      FirmwareTransfer(s2, imageOf(70000), version: 'v').run(),
      throwsA(isA<FirmwareTransferException>().having((e) => e.message, 'message', contains('USB cable'))),
    );
    await s.close();
    await s2.close();
  });

  test('a failed check at the end says why and that the old firmware stays', () async {
    final u = UpdatingNode()..failEnd = 'this firmware is for a different board';
    final s = await open(u);
    await expectLater(
      FirmwareTransfer(s, imageOf(5000), version: 'v').run(),
      throwsA(
        isA<FirmwareTransferException>()
            .having((e) => e.message, 'message', contains('different board'))
            .having((e) => e.message, 'message', contains('keeps its current firmware')),
      ),
    );
    expect(u.accepted, isNull);
    await s.close();
  });

  test('cancel stops at the next window and tells the radio', () async {
    final u = UpdatingNode();
    final s = await open(u);
    late final FirmwareTransfer t;
    t = FirmwareTransfer(s, imageOf(70000), version: 'v');
    await expectLater(
      t.run(
        onProgress: (sent, _) {
          if (sent > 5000) t.cancel();
        },
      ),
      throwsA(isA<FirmwareTransferException>().having((e) => e.cancelled, 'cancelled', isTrue)),
    );
    expect(u.aborts, 1);
    expect(u.accepted, isNull);
    expect(u.dataFrames, lessThan(100));
    await s.close();
  });

  test('a link that drops midway fails with a clear message', () async {
    final u = UpdatingNode()..dropLinkAt = 10000;
    final s = await open(u);
    await expectLater(
      FirmwareTransfer(s, imageOf(70000), version: 'v').run(),
      throwsA(
        isA<FirmwareTransferException>().having(
          (e) => e.message,
          'message',
          contains('connection to the radio dropped'),
        ),
      ),
    );
    expect(u.accepted, isNull);
  });
}
