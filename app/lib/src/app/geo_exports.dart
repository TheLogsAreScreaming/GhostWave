/// Coverage walks, trails and waypoints as GPX and KML.
library;

import '../data/coverage_sample.dart';
import '../data/geo_export.dart';
import '../data/team_trails.dart';
import '../data/waypoints.dart';

/// A walk's pings as points coloured by result (delivered, failed, waiting),
/// plus the path walked. [samples] come from `sampleOf`, oldest first.
({List<GeoPoint> points, List<GeoTrack> tracks}) walkGeo(String destName, List<CoverageSample> samples) {
  final points = <GeoPoint>[];
  for (final (i, s) in samples.indexed) {
    final (word, style) = switch (s.outcome) {
      CoverageOutcome.delivered => ('delivered', GeoStyle.good),
      CoverageOutcome.failed => ('not delivered', GeoStyle.bad),
      CoverageOutcome.pending => ('waiting', GeoStyle.pending),
    };
    final signal = s.rssiDbm == null ? '' : ' (${s.rssiDbm} dBm)';
    points.add(
      GeoPoint(
        lat: s.latitude,
        lon: s.longitude,
        name: 'Ping ${i + 1}: $word',
        time: s.recordedAt,
        description: 'Ping to $destName, $word$signal',
        style: style,
      ),
    );
  }
  final path = GeoTrack(
    name: 'Walk toward $destName',
    points: [for (final s in samples) GeoPoint(lat: s.latitude, lon: s.longitude, name: '', time: s.recordedAt)],
  );
  return (points: points, tracks: samples.length < 2 ? const [] : [path]);
}

/// Each node's trail as a track named by [names].
List<GeoTrack> trailTracks(Map<int, List<TrailFix>> trails, Map<int, String> names) => [
  for (final MapEntry(:key, :value) in trails.entries)
    if (value.isNotEmpty)
      GeoTrack(
        name: names[key] ?? key.toRadixString(16),
        points: [for (final f in value) GeoPoint(lat: f.latitude, lon: f.longitude, name: '', time: f.at)],
      ),
];

/// Waypoints as points: name, kind and note.
List<GeoPoint> waypointPoints(Iterable<Waypoint> waypoints) => [
  for (final w in waypoints)
    GeoPoint(
      lat: w.pos.lat,
      lon: w.pos.lon,
      name: w.name.isEmpty ? w.kind.label : w.name,
      time: w.at,
      description: [w.kind.label, if (w.note.isNotEmpty) w.note].join(': '),
    ),
];
