// GPX and KML export: well formed, escaped, coordinates in each format's order.
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/app/geo_exports.dart';
import 'package:ghostwave_app/src/data/coverage_sample.dart';
import 'package:ghostwave_app/src/data/geo_export.dart';
import 'package:ghostwave_app/src/data/team_trails.dart';

CoverageSample _s(CoverageOutcome o, double lat, {int? rssi}) => CoverageSample(
  sessionId: 'w1',
  clientMessageId: 1,
  destinationNodeId: 0x11223344,
  latitude: lat,
  longitude: -113.99,
  recordedAt: DateTime.utc(2026, 12, 11, 9),
  outcome: o,
  rssiDbm: rssi,
);

void main() {
  const pt = GeoPoint(lat: 46.87, lon: -113.99, name: 'Camp <A> & "B"', description: 'water & shade');

  test('GPX: waypoints and tracks, latitude first, names escaped', () {
    final gpx = toGpx(
      points: [pt],
      tracks: [
        GeoTrack(
          name: 'Me',
          points: [GeoPoint(lat: 1, lon: 2, name: '', time: DateTime.utc(2026, 12, 11, 9, 30))],
        ),
      ],
    );
    expect(gpx, startsWith('<?xml version="1.0" encoding="UTF-8"?>'));
    expect(gpx, contains('<wpt lat="46.87" lon="-113.99">'));
    expect(gpx, contains('<name>Camp &lt;A&gt; &amp; "B"</name>'));
    expect(gpx, contains('<desc>water &amp; shade</desc>'));
    expect(gpx, contains('<trkpt lat="1.0" lon="2.0"><time>2026-12-11T09:30:00.000Z</time></trkpt>'));
    expect(gpx.trim(), endsWith('</gpx>'));
  });

  test('KML: longitude first, coloured styles, lines for tracks', () {
    final kml = toKml(
      name: 'Test & more',
      points: [const GeoPoint(lat: 46.87, lon: -113.99, name: 'p', style: GeoStyle.bad)],
      tracks: [
        const GeoTrack(
          name: 't',
          points: [
            GeoPoint(lat: 1, lon: 2, name: ''),
            GeoPoint(lat: 3, lon: 4, name: ''),
          ],
        ),
      ],
    );
    expect(kml, contains('<name>Test &amp; more</name>'));
    expect(kml, contains('<coordinates>-113.99,46.87</coordinates>'));
    expect(kml, contains('<styleUrl>#bad</styleUrl>'));
    expect(kml, contains('<Style id="good">'));
    expect(kml, contains('<LineString><coordinates>2.0,1.0 4.0,3.0</coordinates></LineString>'));
    expect(kml.trim(), endsWith('</Document></kml>'));
  });

  test('a walk: each ping coloured by its result, signal only when delivered, plus the path', () {
    final geo = walkGeo('Base', [
      _s(CoverageOutcome.delivered, 46.0, rssi: -92),
      _s(CoverageOutcome.failed, 46.1),
      _s(CoverageOutcome.pending, 46.2),
    ]);
    expect(geo.points.map((p) => p.style), [GeoStyle.good, GeoStyle.bad, GeoStyle.pending]);
    expect(geo.points.first.name, 'Ping 1: delivered');
    expect(geo.points.first.description, 'Ping to Base, delivered (-92 dBm)');
    expect(geo.points[1].description, 'Ping to Base, not delivered');
    expect(geo.tracks.single.points, hasLength(3));
    expect(walkGeo('Base', [_s(CoverageOutcome.failed, 46)]).tracks, isEmpty, reason: 'one point is no path');
  });

  test('trails become one track per node, named', () {
    final t = trailTracks(
      {
        7: [TrailFix(latitude: 1, longitude: 2, at: DateTime.utc(2026))],
        8: const [],
      },
      {7: 'Me'},
    );
    expect(t.single.name, 'Me');
  });
}
