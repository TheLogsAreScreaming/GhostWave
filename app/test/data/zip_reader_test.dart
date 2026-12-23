// The small ZIP reader used for firmware release files, checked against
// archives written by dart:io's own deflate.
import 'dart:io' show ZLibEncoder;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/data/zip_reader.dart';

/// A ZIP with [files]; `deflate` picks the method for each.
Uint8List zipOf(Map<String, List<int>> files, {bool deflate = true, String comment = ''}) {
  final out = BytesBuilder();
  final dir = BytesBuilder();
  var count = 0;
  void u16(BytesBuilder b, int v) => b.add([v & 0xFF, (v >> 8) & 0xFF]);
  void u32(BytesBuilder b, int v) => b.add([v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF]);
  files.forEach((name, data) {
    final packed = deflate ? ZLibEncoder(raw: true).convert(data) : data;
    final at = out.length;
    u32(out, 0x04034b50);
    u16(out, 20);
    u16(out, 0);
    u16(out, deflate ? 8 : 0);
    u32(out, 0);
    u32(out, 0); // crc: not checked by the reader
    u32(out, packed.length);
    u32(out, data.length);
    u16(out, name.length);
    u16(out, 4);
    out.add(name.codeUnits);
    out.add([1, 2, 3, 4]); // a local extra field the reader must step over
    out.add(packed);
    u32(dir, 0x02014b50);
    u16(dir, 20);
    u16(dir, 20);
    u16(dir, 0);
    u16(dir, deflate ? 8 : 0);
    u32(dir, 0);
    u32(dir, 0);
    u32(dir, packed.length);
    u32(dir, data.length);
    u16(dir, name.length);
    u16(dir, 0);
    u16(dir, 0);
    u16(dir, 0);
    u16(dir, 0);
    u32(dir, 0);
    u32(dir, at);
    dir.add(name.codeUnits);
    count++;
  });
  final dirAt = out.length;
  final d = dir.toBytes();
  out.add(d);
  u32(out, 0x06054b50);
  u16(out, 0);
  u16(out, 0);
  u16(out, count);
  u16(out, count);
  u32(out, d.length);
  u32(out, dirAt);
  u16(out, comment.length);
  out.add(comment.codeUnits);
  return out.toBytes();
}

void main() {
  final big = [for (var i = 0; i < 50000; i++) (i * 7) & 0xFF];

  test('reads a deflated and a stored entry back byte for byte', () {
    final zip = zipOf({'SHA256SUMS': 'abc  firmware-merged.bin\n'.codeUnits, 'firmware-merged.bin': big});
    expect(readZipEntry(zip, 'firmware-merged.bin'), big);
    expect(String.fromCharCodes(readZipEntry(zip, 'SHA256SUMS')!), 'abc  firmware-merged.bin\n');
    expect(readZipEntry(zip, 'missing.bin'), isNull);
    expect(readZipEntry(zipOf({'a': big}, deflate: false), 'a'), big);
    expect(readZipEntry(zipOf({'a': big}, comment: 'made by a test'), 'a'), big);
  });

  test('refuses what it can\'t trust', () {
    expect(() => readZipEntry(Uint8List.fromList(big), 'a'), throwsA(isA<ZipException>()));
    expect(() => readZipEntry(Uint8List(5), 'a'), throwsA(isA<ZipException>()));
    final zip = zipOf({'a': big});
    expect(() => readZipEntry(zip, 'a', maxBytes: 1000), throwsA(isA<ZipException>()));
    // damage inside the packed data
    final bad = Uint8List.fromList(zip);
    for (var i = 40; i < 80; i++) {
      bad[i] ^= 0xFF;
    }
    expect(() => readZipEntry(bad, 'a'), throwsA(isA<ZipException>()));
  });
}
