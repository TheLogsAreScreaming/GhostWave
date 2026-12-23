// Firmware update logic with no radio: release choice, version order, cutting
// the firmware out of a whole-flash image, and the windows it is sent in.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/data/firmware_update.dart';

/// A whole-flash image shaped like a release: boot loader space, a partition
/// table at 0x8000 with two firmware slots, and a firmware image of
/// [segments] at [appAt].
Uint8List flashImage({
  int appAt = 0x10000,
  int slot = 0x140000,
  List<int> segments = const [1000, 37],
  bool hash = true,
  int trailing = 0,
}) {
  final app = BytesBuilder();
  app.add([0xE9, segments.length, 2, 0x3F, ...List.filled(19, 0), hash ? 1 : 0]);
  for (final n in segments) {
    app.add([0, 0, 0, 0x40, n & 0xFF, (n >> 8) & 0xFF, (n >> 16) & 0xFF, (n >> 24) & 0xFF]);
    app.add(List.filled(n, 0x5A));
  }
  var len = app.length + 1;
  len = (len + 15) & ~15;
  app.add(List.filled(len - app.length, 0xEF));
  if (hash) app.add(List.filled(32, 0xAB));
  final out = Uint8List(appAt + app.length + trailing);
  void entry(int at, int type, int sub, int offset, int size) {
    out.setAll(at, [0xAA, 0x50, type, sub]);
    ByteData.sublistView(out).setUint32(at + 4, offset, Endian.little);
    ByteData.sublistView(out).setUint32(at + 8, size, Endian.little);
  }

  entry(0x8000, 1, 2, 0x9000, 0x5000); // nvs
  entry(0x8020, 1, 0, 0xE000, 0x2000); // otadata
  entry(0x8040, 0, 0x10, appAt, slot); // app0
  entry(0x8060, 0, 0x11, appAt + slot, slot); // app1
  out.setAll(appAt, app.toBytes());
  return out;
}

Map<String, Object?> release(String tag, {String? file, int size = 500000, String? digest, bool draft = false}) => {
  'tag_name': tag,
  'draft': draft,
  'html_url': 'https://example.org/releases/$tag',
  'assets': [
    {'name': 'SHA256SUMS', 'browser_download_url': 'https://example.org/sums', 'size': 100},
    {
      'name': file ?? 'ghostwave-${tag.substring(3)}-installer.zip',
      'browser_download_url': 'https://example.org/dl/$tag.zip',
      'size': size,
      'digest': ?digest,
    },
  ],
};

void main() {
  test('a radio\'s firmware name is split into board and version', () {
    final n = FirmwareName.parse('ghostwave-heltec_v3 0.1.0-dev.21')!;
    expect(n.board, 'heltec_v3');
    expect(n.version, '0.1.0-dev.21');
    expect(FirmwareName.parse('ghostwaved'), isNull);
    expect(FirmwareName.parse('ghostwave-heltec_v3'), isNull);
    expect(FirmwareName.parse('fake'), isNull);
  });

  test('versions order by their numbers, not as text', () {
    expect(compareFirmwareVersions('0.1.0-dev.9', '0.1.0-dev.10'), lessThan(0));
    expect(compareFirmwareVersions('0.1.0-dev.21', '0.1.0-dev.21'), 0);
    expect(compareFirmwareVersions('0.2.0-dev.1', '0.1.0-dev.99'), greaterThan(0));
    expect(compareFirmwareVersions('0.1.0', '0.1.0-dev.5'), lessThan(0), reason: 'documented: more numbers is newer');
  });

  test('the newest release for this board is picked, whatever order they come in', () {
    final list = [
      release('app-v0.1.0-dev.53'),
      release('fw-heltec_v3-v0.1.0-dev.9+build.aaaaaaaaaaaa'),
      release('fw-heltec_v3-v0.1.0-dev.22+build.bbbbbbbbbbbb', digest: 'sha256:ABCDEF'),
      release('fw-heltec_v3-v0.1.0-dev.21+build.cccccccccccc'),
      release('fw-heltec_v4-v0.1.0-dev.30+build.dddddddddddd'),
      release('fw-heltec_v3-v0.1.0-dev.40+build.eeeeeeeeeeee', draft: true),
      release('fw-heltec_v3-v0.1.0-dev.41+build.ffffffffffff', file: 'ghostwave-heltec_v3-0.1.0-dev.41.uf2'),
      'not a release',
      null,
    ];
    final r = newestFirmwareFor('heltec_v3', list)!;
    expect(r.version, '0.1.0-dev.22');
    expect(r.tag, 'fw-heltec_v3-v0.1.0-dev.22+build.bbbbbbbbbbbb');
    expect(r.sha256, 'abcdef');
    expect(r.size, 500000);
    expect(r.url.toString(), 'https://example.org/dl/fw-heltec_v3-v0.1.0-dev.22+build.bbbbbbbbbbbb.zip');
    expect(newestFirmwareFor('t_deck', list), isNull);
    // a board whose name starts the same is another board
    expect(newestFirmwareFor('heltec_v', list), isNull);
    expect(newestFirmwareFor('heltec_v4', list)!.version, '0.1.0-dev.30');
  });

  test('a download that is not https is never offered', () {
    final r = release('fw-heltec_v3-v0.1.0-dev.22+build.bbbbbbbbbbbb');
    ((r['assets']! as List)[1] as Map)['browser_download_url'] = 'http://example.org/x.zip';
    expect(newestFirmwareFor('heltec_v3', [r]), isNull);
  });

  test('the firmware is cut out of a whole-flash image at its exact length', () {
    final merged = flashImage();
    final fw = firmwareFromFlashImage(merged);
    // 24 header + (8+1000) + (8+37) = 1077, +1 checksum, padded to 1088, + 32 hash
    expect(fw.length, 1120);
    expect(fw[0], 0xE9);
    expect(fw.sublist(fw.length - 32), List.filled(32, 0xAB));
    // bytes after the image (padding a tool might add) are not sent
    expect(firmwareFromFlashImage(flashImage(trailing: 4096)).length, 1120);
    // no appended hash
    expect(firmwareFromFlashImage(flashImage(hash: false)).length, 1088);
    // another layout: the table decides where the firmware starts
    final moved = firmwareFromFlashImage(flashImage(appAt: 0x20000));
    expect(moved.length, 1120);
  });

  test('files that are not a firmware release are refused in plain words', () {
    expect(() => firmwareFromFlashImage(Uint8List(0x20000)), throwsA(isA<FirmwareFileException>()));
    final noApp = flashImage()..[0x10000] = 0;
    expect(() => firmwareFromFlashImage(noApp), throwsA(isA<FirmwareFileException>()));
    final merged = flashImage();
    final short = Uint8List.sublistView(merged, 0, merged.length - 40);
    expect(
      () => firmwareFromFlashImage(short),
      throwsA(isA<FirmwareFileException>().having((e) => e.message, 'message', contains('cut short'))),
    );
    expect(
      () => firmwareFromFlashImage(flashImage(slot: 1024)),
      throwsA(isA<FirmwareFileException>().having((e) => e.message, 'message', contains('bigger than the slot'))),
    );
    expect(() => firmwareFromFlashImage(Uint8List(10)), throwsA(isA<FirmwareFileException>()));
  });

  test('windows cover the image in order with no gap and no overlap', () {
    expect(updateWindow(from: 0, size: 1000, maxData: 144, window: 8), [
      (0, 144), (144, 144), (288, 144), (432, 144), (576, 144), (720, 144), (864, 136), //
    ]);
    expect(updateWindow(from: 0, size: 5000, maxData: 144, window: 8).length, 8);
    expect(updateWindow(from: 4990, size: 5000, maxData: 144, window: 8), [(4990, 10)]);
    expect(updateWindow(from: 5000, size: 5000, maxData: 144, window: 8), isEmpty);
    var at = 0;
    while (at < 70000) {
      final w = updateWindow(from: at, size: 70000, maxData: 144, window: 8);
      for (final (off, n) in w) {
        expect(off, at);
        at += n;
      }
    }
    expect(at, 70000);
  });

  test('time left is only said once there is something to go on', () {
    expect(updateTimeLeft(0, 1000, const Duration(seconds: 30)), isNull);
    expect(updateTimeLeft(100, 1000, const Duration(seconds: 2)), isNull);
    expect(updateTimeLeft(1000, 1000, const Duration(seconds: 30)), isNull);
    expect(updateTimeLeft(250, 1000, const Duration(seconds: 60)), 'about 3 min left');
    expect(updateTimeLeft(900, 1000, const Duration(seconds: 90)), 'less than a minute left');
  });
}
