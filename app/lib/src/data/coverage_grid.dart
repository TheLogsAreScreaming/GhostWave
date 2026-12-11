/// Coverage squares: every walk's pings binned into a grid of squares about
/// [kCoverageCellMeters] wide, each showing the best result anyone got there.
/// The squares stay put whatever the walks were, so two walks through the
/// same spot land in the same square.
library;

import 'dart:math' as math;

import 'coverage_sample.dart';

/// Side of one square, metres.
const double kCoverageCellMeters = 150;

const double _metersPerDegreeLat = 111320;

/// Best first: a square shows its best ping's class.
const List<String> kCoverageClassRank = ['strong', 'fair', 'weak', 'delivered-unmeasured', 'failed', 'pending'];

/// One grid square and what was heard in it.
class CoverageSquare {
  /// Creates a square.
  const CoverageSquare({
    required this.row,
    required this.col,
    required this.south,
    required this.west,
    required this.north,
    required this.east,
    required this.best,
    required this.pings,
    required this.delivered,
    this.bestRssi,
  });

  /// Grid row (latitude band).
  final int row;

  /// Grid column within the row.
  final int col;

  /// Southern edge, degrees.
  final double south;

  /// Western edge, degrees.
  final double west;

  /// Northern edge, degrees.
  final double north;

  /// Eastern edge, degrees.
  final double east;

  /// The best class of any ping here (see [kCoverageClassRank]).
  final String best;

  /// Pings sent from inside the square.
  final int pings;

  /// Of those, how many were delivered.
  final int delivered;

  /// Strongest delivered signal here, dBm.
  final int? bestRssi;

  /// The corners, south-west first, going round.
  List<(double, double)> get corners => [(south, west), (north, west), (north, east), (south, east)];
}

/// Bins [samples] into squares of [cellMeters]. Rows are bands of latitude;
/// columns are as wide in metres as rows are tall at the band's middle, so
/// the squares stay square away from the equator.
List<CoverageSquare> coverageSquares(Iterable<CoverageSample> samples, {double cellMeters = kCoverageCellMeters}) {
  final latStep = cellMeters / _metersPerDegreeLat;
  final cells = <(int, int), List<CoverageSample>>{};
  for (final s in samples) {
    if (!s.latitude.isFinite || !s.longitude.isFinite) continue;
    final row = (s.latitude / latStep).floor();
    final lonStep = _lonStep(row, latStep, cellMeters);
    final col = (s.longitude / lonStep).floor();
    (cells[(row, col)] ??= []).add(s);
  }
  final out = <CoverageSquare>[];
  for (final MapEntry(key: (row, col), value: list) in cells.entries) {
    final lonStep = _lonStep(row, latStep, cellMeters);
    var bestRank = kCoverageClassRank.length - 1;
    var delivered = 0;
    int? bestRssi;
    for (final s in list) {
      final rank = kCoverageClassRank.indexOf(s.mapClass);
      if (rank >= 0 && rank < bestRank) bestRank = rank;
      if (s.outcome == CoverageOutcome.delivered) {
        delivered++;
        if (s.rssiDbm case final r? when bestRssi == null || r > bestRssi) bestRssi = r;
      }
    }
    out.add(
      CoverageSquare(
        row: row,
        col: col,
        south: row * latStep,
        north: (row + 1) * latStep,
        west: col * lonStep,
        east: (col + 1) * lonStep,
        best: kCoverageClassRank[bestRank],
        pings: list.length,
        delivered: delivered,
        bestRssi: bestRssi,
      ),
    );
  }
  out.sort((a, b) => a.row != b.row ? a.row.compareTo(b.row) : a.col.compareTo(b.col));
  return out;
}

double _lonStep(int row, double latStep, double cellMeters) {
  final mid = ((row + 0.5) * latStep).clamp(-89.0, 89.0);
  return cellMeters / (_metersPerDegreeLat * math.cos(mid * math.pi / 180));
}
