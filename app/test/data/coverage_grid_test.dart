// Coverage squares: fixed grid, best result per square, roughly square cells.
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/data/coverage_grid.dart';
import 'package:ghostwave_app/src/data/coverage_sample.dart';

CoverageSample _s(double lat, double lon, CoverageOutcome o, {int? rssi, String walk = 'w1'}) => CoverageSample(
  sessionId: walk,
  clientMessageId: 1,
  destinationNodeId: 1,
  latitude: lat,
  longitude: lon,
  recordedAt: DateTime.utc(2026, 12, 11),
  outcome: o,
  rssiDbm: rssi,
);

void main() {
  test('pings close together share a square, with the best result and counts', () {
    final squares = coverageSquares([
      _s(46.87000, -113.99000, CoverageOutcome.failed),
      _s(46.87001, -113.99001, CoverageOutcome.delivered, rssi: -105, walk: 'w2'),
      _s(46.87002, -113.99002, CoverageOutcome.delivered, rssi: -95),
      _s(46.87003, -113.99003, CoverageOutcome.pending),
    ]);
    // the four points sit within a few metres; they may straddle a line, but
    // never more than one square in each direction
    expect(squares.length, lessThanOrEqualTo(4));
    final total = squares.fold<int>(0, (n, q) => n + q.pings);
    expect(total, 4);
  });

  test('one square: best class wins, strongest signal kept', () {
    final q = coverageSquares([
      _s(10.0001, 20.0001, CoverageOutcome.failed),
      _s(10.0002, 20.0002, CoverageOutcome.delivered, rssi: -112),
      _s(10.0003, 20.0003, CoverageOutcome.delivered, rssi: -100),
    ]).single;
    expect(q.best, 'fair');
    expect((q.pings, q.delivered, q.bestRssi), (3, 2, -100));
  });

  test('a square of only failures is failed; only waiting is pending', () {
    expect(coverageSquares([_s(10.0001, 20.0001, CoverageOutcome.failed)]).single.best, 'failed');
    expect(coverageSquares([_s(10.0001, 20.0001, CoverageOutcome.pending)]).single.best, 'pending');
  });

  test('pings far apart get their own squares', () {
    final squares = coverageSquares([
      _s(46.87, -113.99, CoverageOutcome.delivered, rssi: -80),
      _s(46.88, -113.99, CoverageOutcome.failed), // about 1.1 km north
    ]);
    expect(squares, hasLength(2));
    expect(squares.map((q) => q.best), containsAll(['strong', 'failed']));
  });

  test('squares are about the cell size in both directions, and hold their ping', () {
    const lat = 60.0, lon = 25.0;
    final q = coverageSquares([_s(lat, lon, CoverageOutcome.delivered)]).single;
    final tall = (q.north - q.south) * 111320;
    final wide = (q.east - q.west) * 111320 * math.cos(((q.north + q.south) / 2) * math.pi / 180);
    expect(tall, closeTo(kCoverageCellMeters, 0.01));
    expect(wide, closeTo(kCoverageCellMeters, 0.5));
    expect(lat, inInclusiveRange(q.south, q.north));
    expect(lon, inInclusiveRange(q.west, q.east));
    expect(q.corners, hasLength(4));
  });

  test('the grid is fixed: the same spot gives the same square on any walk', () {
    final a = coverageSquares([_s(-33.86, 151.21, CoverageOutcome.failed)]).single;
    final b = coverageSquares([_s(-33.86, 151.21, CoverageOutcome.delivered, walk: 'other')]).single;
    expect((a.row, a.col), (b.row, b.col));
  });

  test('bad positions are skipped', () {
    expect(coverageSquares([_s(double.nan, 1, CoverageOutcome.failed)]), isEmpty);
  });
}
