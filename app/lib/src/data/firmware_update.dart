/// Updating a radio's firmware from the app (node protocol 1.21): which
/// release fits the connected radio, taking the firmware out of the release
/// file, and cutting it into the parts the radio accepts. No I/O here.
library;

import 'dart:typed_data';

/// What is wrong with a firmware file or release, in words a user can read.
class FirmwareFileException implements Exception {
  /// Creates the exception.
  const FirmwareFileException(this.message);

  /// Why the file can't be used.
  final String message;

  @override
  String toString() => 'FirmwareFileException: $message';
}

/// A radio's `NodeInfo.firmware`, split: `ghostwave-heltec_v3 0.1.0-dev.21`.
class FirmwareName {
  /// Creates the name.
  const FirmwareName(this.board, this.version);

  /// The board this firmware was built for, e.g. `heltec_v3`.
  final String board;

  /// Its version, e.g. `0.1.0-dev.21`.
  final String version;

  /// Reads [text], or returns null for anything that is not radio firmware
  /// (a Pi node says `ghostwaved`).
  static FirmwareName? parse(String text) {
    final m = RegExp(r'^ghostwave-([a-z0-9_]+) (\S+)$').firstMatch(text.trim());
    return m == null ? null : FirmwareName(m.group(1)!, m.group(2)!);
  }
}

/// Orders versions like `0.1.0-dev.21`: by their numbers, left to right. A
/// version with more numbers is newer when the shared ones are equal.
/// Negative when [a] is older than [b].
int compareFirmwareVersions(String a, String b) {
  List<int> nums(String v) => [for (final m in RegExp(r'\d+').allMatches(v)) int.parse(m.group(0)!)];
  final x = nums(a), y = nums(b);
  for (var i = 0; i < x.length && i < y.length; i++) {
    if (x[i] != y[i]) return x[i] < y[i] ? -1 : 1;
  }
  return x.length.compareTo(y.length);
}

/// One published firmware build for one board.
class FirmwareRelease {
  /// Creates the release.
  const FirmwareRelease({
    required this.board,
    required this.version,
    required this.tag,
    required this.fileName,
    required this.url,
    required this.size,
    required this.pageUrl,
    this.sha256,
  });

  /// The board it is for.
  final String board;

  /// Its version, e.g. `0.1.0-dev.22`.
  final String version;

  /// The release tag.
  final String tag;

  /// The installer file's name.
  final String fileName;

  /// Where the installer file is downloaded from.
  final Uri url;

  /// The installer file's size in bytes.
  final int size;

  /// The release's page, with its notes.
  final Uri pageUrl;

  /// The installer file's SHA-256 in hex as the release host reports it, or
  /// null when it reports none.
  final String? sha256;
}

/// The newest firmware for [board] among [releases], the decoded JSON list of
/// the releases repository (GitHub's `GET /repos/…/releases`). Null if there
/// is none. Drafts and entries that are not shaped like a release are skipped.
FirmwareRelease? newestFirmwareFor(String board, List<Object?> releases) {
  FirmwareRelease? best;
  final tagRe = RegExp('^fw-${RegExp.escape(board)}-v([0-9][0-9A-Za-z.-]*?)(\\+build\\.[0-9a-f]+)?\$');
  for (final r in releases) {
    if (r is! Map || r['draft'] == true) continue;
    final tag = r['tag_name'];
    if (tag is! String) continue;
    final m = tagRe.firstMatch(tag);
    if (m == null) continue;
    final assets = r['assets'];
    if (assets is! List) continue;
    for (final a in assets) {
      if (a is! Map) continue;
      final name = a['name'], url = a['browser_download_url'], size = a['size'], digest = a['digest'];
      if (name is! String || url is! String || size is! int || !name.endsWith('-installer.zip')) continue;
      final uri = Uri.tryParse(url);
      final page = r['html_url'] is String ? Uri.tryParse(r['html_url'] as String) : null;
      if (uri == null || uri.scheme != 'https') continue;
      final candidate = FirmwareRelease(
        board: board,
        version: m.group(1)!,
        tag: tag,
        fileName: name,
        url: uri,
        size: size,
        pageUrl: page ?? uri,
        sha256: digest is String && digest.startsWith('sha256:') ? digest.substring(7).toLowerCase() : null,
      );
      if (best == null || compareFirmwareVersions(candidate.version, best.version) > 0) best = candidate;
      break;
    }
  }
  return best;
}

int _u32(Uint8List b, int at) => b[at] | b[at + 1] << 8 | b[at + 2] << 16 | b[at + 3] << 24;

/// The firmware itself, cut out of a release's whole-flash image.
///
/// A release holds one image of the whole flash: boot loader, partition table
/// and firmware. An update replaces only the firmware, so this reads the
/// partition table at 0x8000 for where the first firmware slot starts and how
/// big a slot is, then the firmware's own header for its exact length.
/// Throws [FirmwareFileException] if [merged] is not such an image.
Uint8List firmwareFromFlashImage(Uint8List merged) {
  const tableAt = 0x8000, entry = 32;
  int? start, slot;
  for (var at = tableAt; at + entry <= merged.length && at < tableAt + 0xC00; at += entry) {
    if (merged[at] != 0xAA || merged[at + 1] != 0x50) break;
    final type = merged[at + 2], sub = merged[at + 3];
    // type 0 = firmware; subtype 0x10 = the first of the two update slots
    if (type == 0 && sub == 0x10) {
      start = _u32(merged, at + 4);
      slot = _u32(merged, at + 8);
      break;
    }
  }
  if (start == null || slot == null) {
    throw const FirmwareFileException(
      'The release file has no firmware slot table. It may be for a different kind of board.',
    );
  }
  if (start + 24 > merged.length || merged[start] != 0xE9) {
    throw const FirmwareFileException('The release file holds no firmware where its table says.');
  }
  // Image header: magic, segment count, ..., byte 23 says a SHA-256 follows.
  final segments = merged[start + 1];
  final hashAppended = merged[start + 23] == 1;
  var at = start + 24;
  for (var i = 0; i < segments; i++) {
    if (at + 8 > merged.length) throw const FirmwareFileException('The firmware in the release file is cut short.');
    at += 8 + _u32(merged, at + 4);
  }
  // One checksum byte, padded so the image ends on a 16-byte boundary.
  var length = at - start + 1;
  length = (length + 15) & ~15;
  if (hashAppended) length += 32;
  if (segments == 0 || start + length > merged.length) {
    throw const FirmwareFileException('The firmware in the release file is cut short.');
  }
  if (length > slot) throw const FirmwareFileException('The firmware is bigger than the slot it must fit.');
  return Uint8List.sublistView(merged, start, start + length);
}

/// The parts of one window: (offset, length) pairs starting at [from], each at
/// most [maxData] bytes, at most [window] of them, never past [size].
List<(int, int)> updateWindow({required int from, required int size, required int maxData, required int window}) {
  final parts = <(int, int)>[];
  for (var off = from; off < size && parts.length < window;) {
    final n = size - off < maxData ? size - off : maxData;
    parts.add((off, n));
    off += n;
  }
  return parts;
}

/// "about 4 min left", from [sent] of [total] bytes in [elapsed]. Null until
/// enough has gone to judge the speed.
String? updateTimeLeft(int sent, int total, Duration elapsed) {
  if (sent <= 0 || sent >= total || elapsed.inSeconds < 5) return null;
  final seconds = (elapsed.inMilliseconds * (total - sent) / sent / 1000).round();
  if (seconds < 50) return 'less than a minute left';
  final minutes = (seconds / 60).round();
  return 'about $minutes min left';
}
