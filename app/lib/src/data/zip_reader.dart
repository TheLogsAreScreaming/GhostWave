/// Reads one file out of a ZIP archive held in memory. Enough for a firmware
/// release file: stored or deflated entries, no encryption, no ZIP64.
library;

import 'dart:io' show ZLibDecoder;
import 'dart:typed_data';

/// The ZIP could not be read.
class ZipException implements Exception {
  /// Creates the exception.
  const ZipException(this.message);

  /// What was wrong.
  final String message;

  @override
  String toString() => 'ZipException: $message';
}

int _u16(Uint8List b, int at) => b[at] | b[at + 1] << 8;
int _u32(Uint8List b, int at) => b[at] | b[at + 1] << 8 | b[at + 2] << 16 | b[at + 3] << 24;

/// The bytes of the entry called [name] in [zip], or null if it has none.
/// Refuses an entry that unpacks to more than [maxBytes], so a damaged or
/// hostile archive can't fill memory. Throws [ZipException] on a bad archive.
Uint8List? readZipEntry(Uint8List zip, String name, {int maxBytes = 32 * 1024 * 1024}) {
  // The end record is the last 22 bytes, or sits before a trailing comment.
  var end = -1;
  for (var at = zip.length - 22; at >= 0 && at >= zip.length - 22 - 0xFFFF; at--) {
    if (_u32(zip, at) == 0x06054b50) {
      end = at;
      break;
    }
  }
  if (end < 0) throw const ZipException('not a ZIP file');
  final count = _u16(zip, end + 10);
  var at = _u32(zip, end + 16);
  for (var i = 0; i < count; i++) {
    if (at + 46 > zip.length || _u32(zip, at) != 0x02014b50) throw const ZipException('bad ZIP directory');
    final flags = _u16(zip, at + 8), method = _u16(zip, at + 10);
    final packed = _u32(zip, at + 20), size = _u32(zip, at + 24);
    final nameLen = _u16(zip, at + 28), extraLen = _u16(zip, at + 30), commentLen = _u16(zip, at + 32);
    final local = _u32(zip, at + 42);
    if (at + 46 + nameLen > zip.length) throw const ZipException('bad ZIP directory');
    final entry = String.fromCharCodes(zip, at + 46, at + 46 + nameLen);
    at += 46 + nameLen + extraLen + commentLen;
    if (entry != name) continue;
    if (flags & 1 != 0) throw const ZipException('the ZIP entry is encrypted');
    if (size > maxBytes || packed > zip.length) throw const ZipException('the ZIP entry is too large');
    if (local + 30 > zip.length || _u32(zip, local) != 0x04034b50) throw const ZipException('bad ZIP entry');
    final data = local + 30 + _u16(zip, local + 26) + _u16(zip, local + 28);
    if (data + packed > zip.length) throw const ZipException('the ZIP entry is cut short');
    final raw = Uint8List.sublistView(zip, data, data + packed);
    final Uint8List out;
    if (method == 0) {
      out = raw;
    } else if (method == 8) {
      try {
        out = Uint8List.fromList(ZLibDecoder(raw: true).convert(raw));
      } on Object {
        throw const ZipException('the ZIP entry is damaged');
      }
    } else {
      throw ZipException('unsupported ZIP compression ($method)');
    }
    if (out.length != size) throw const ZipException('the ZIP entry has the wrong length');
    return out;
  }
  return null;
}
