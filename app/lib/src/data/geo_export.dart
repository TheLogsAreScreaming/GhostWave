/// GPX 1.1 and KML 2.2 export of points and tracks, for mapping apps and
/// Google Earth. Pure Dart: no I/O.
library;

import 'dart:convert';

/// How a point is drawn in KML.
enum GeoStyle {
  /// A plain marker.
  plain,

  /// A good result (green).
  good,

  /// A failed result (red).
  bad,

  /// No result yet (grey).
  pending,
}

/// One named point.
class GeoPoint {
  /// Creates a point.
  const GeoPoint({
    required this.lat,
    required this.lon,
    required this.name,
    this.time,
    this.description = '',
    this.style = GeoStyle.plain,
  });

  /// Latitude, degrees.
  final double lat;

  /// Longitude, degrees.
  final double lon;

  /// Label.
  final String name;

  /// When, if known.
  final DateTime? time;

  /// Longer text.
  final String description;

  /// How it is drawn in KML.
  final GeoStyle style;
}

/// One line of positions over time.
class GeoTrack {
  /// Creates a track.
  const GeoTrack({required this.name, required this.points});

  /// Label.
  final String name;

  /// Positions, oldest first (their names are not used).
  final List<GeoPoint> points;
}

const _esc = HtmlEscape(HtmlEscapeMode.element);
const _attr = HtmlEscape(HtmlEscapeMode.attribute);

String _time(DateTime t) => t.toUtc().toIso8601String();

/// GPX 1.1: [points] as waypoints, [tracks] as tracks.
String toGpx({List<GeoPoint> points = const [], List<GeoTrack> tracks = const []}) {
  final out = StringBuffer(
    '<?xml version="1.0" encoding="UTF-8"?>\n'
    '<gpx version="1.1" creator="GhostWave" xmlns="http://www.topografix.com/GPX/1/1">\n',
  );
  for (final p in points) {
    out.write('<wpt lat="${p.lat}" lon="${p.lon}">');
    if (p.time case final t?) out.write('<time>${_time(t)}</time>');
    out.write('<name>${_esc.convert(p.name)}</name>');
    if (p.description.isNotEmpty) out.write('<desc>${_esc.convert(p.description)}</desc>');
    out.write('</wpt>\n');
  }
  for (final t in tracks) {
    if (t.points.isEmpty) continue;
    out.write('<trk><name>${_esc.convert(t.name)}</name><trkseg>\n');
    for (final p in t.points) {
      out.write('<trkpt lat="${p.lat}" lon="${p.lon}">');
      if (p.time case final time?) out.write('<time>${_time(time)}</time>');
      out.write('</trkpt>\n');
    }
    out.write('</trkseg></trk>\n');
  }
  out.write('</gpx>\n');
  return out.toString();
}

// KML colours are aabbggrr.
const _kmlColours = {
  GeoStyle.plain: 'ff2fa8e0',
  GeoStyle.good: 'ff3cb44b',
  GeoStyle.bad: 'ff2828c6',
  GeoStyle.pending: 'ff9e9e9e',
};

/// KML 2.2 (Google Earth): [points] as placemarks coloured by [GeoStyle],
/// [tracks] as lines. KML puts longitude first.
String toKml({required String name, List<GeoPoint> points = const [], List<GeoTrack> tracks = const []}) {
  final out = StringBuffer(
    '<?xml version="1.0" encoding="UTF-8"?>\n'
    '<kml xmlns="http://www.opengis.net/kml/2.2"><Document>\n'
    '<name>${_esc.convert(name)}</name>\n',
  );
  for (final MapEntry(key: style, value: colour) in _kmlColours.entries) {
    out.write(
      '<Style id="${style.name}"><IconStyle><color>$colour</color></IconStyle>'
      '<LineStyle><color>$colour</color><width>3</width></LineStyle></Style>\n',
    );
  }
  for (final p in points) {
    out.write('<Placemark><name>${_esc.convert(p.name)}</name>');
    if (p.description.isNotEmpty) out.write('<description>${_esc.convert(p.description)}</description>');
    if (p.time case final t?) out.write('<TimeStamp><when>${_time(t)}</when></TimeStamp>');
    out.write('<styleUrl>#${_attr.convert(p.style.name)}</styleUrl>');
    out.write('<Point><coordinates>${p.lon},${p.lat}</coordinates></Point></Placemark>\n');
  }
  for (final t in tracks) {
    if (t.points.isEmpty) continue;
    out.write('<Placemark><name>${_esc.convert(t.name)}</name><styleUrl>#plain</styleUrl><LineString><coordinates>');
    out.write(t.points.map((p) => '${p.lon},${p.lat}').join(' '));
    out.write('</coordinates></LineString></Placemark>\n');
  }
  out.write('</Document></kml>\n');
  return out.toString();
}
