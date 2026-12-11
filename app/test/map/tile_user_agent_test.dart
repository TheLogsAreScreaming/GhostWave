// What the app tells tile servers about itself (OSM tile usage policy).
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/map/offline_maps.dart';

void main() {
  test('tile requests name the installed version and a public page about the app', () {
    expect(
      tileUserAgentFor('0.1.0-dev.47'),
      'GhostWave/0.1.0-dev.47 (+https://github.com/TheLogsAreScreaming/GhostWave-Releases)',
    );
    expect(tileUserAgentFor(null), startsWith('GhostWave/unknown '));
    expect(tileUserAgentFor(''), startsWith('GhostWave/unknown '));
  });
}
