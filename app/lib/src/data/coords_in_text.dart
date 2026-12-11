/// Finds map positions written in ordinary message text.
library;

import '../link/geo.dart';

/// The most positions taken from one message.
const int kMaxCoordsPerMessage = 3;

// "46.87212, -113.99400", "46.87212 -113.994", "geo:46.87,-113.99",
// "46.87212N 113.99400W". Each number needs 3+ decimals (about 100 m) so
// versions, prices and times are never read as places.
final RegExp _pairRe = RegExp(
  r'(?<![\w.\-])(?:geo:)?'
  r'(-?\d{1,2}\.\d{3,7})\s?°?\s?([NSns])?'
  r'\s*[,;]?\s*'
  r'(-?\d{1,3}\.\d{3,7})\s?°?\s?([EWew])?'
  r'(?![\w.])',
);

/// Positions in [text], in order, without repeats, at most [kMaxCoordsPerMessage].
///
/// A pair is latitude then longitude. A hemisphere letter (N/S, E/W) sets the
/// sign and may not be mixed with a minus sign. Out-of-range pairs and 0,0 are
/// skipped.
List<LatLon> coordsInText(String text) {
  final found = <LatLon>[];
  for (final m in _pairRe.allMatches(text)) {
    final lat = _signed(m.group(1)!, m.group(2), 's');
    final lon = _signed(m.group(3)!, m.group(4), 'w');
    if (lat == null || lon == null) continue;
    if (lat.abs() > 90 || lon.abs() > 180 || (lat == 0 && lon == 0)) continue;
    final p = LatLon(lat, lon);
    if (found.any((q) => q.lat == p.lat && q.lon == p.lon)) continue;
    found.add(p);
    if (found.length == kMaxCoordsPerMessage) break;
  }
  return found;
}

double? _signed(String number, String? hemisphere, String negative) {
  final v = double.tryParse(number);
  if (v == null) return null;
  if (hemisphere == null) return v;
  if (v < 0) return null; // "-46.8 S" is ambiguous
  return hemisphere.toLowerCase() == negative ? -v : v;
}
