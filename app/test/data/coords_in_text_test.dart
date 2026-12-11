import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/data/coords_in_text.dart';

void main() {
  List<(double, double)> find(String t) => [for (final p in coordsInText(t)) (p.lat, p.lon)];

  test('reads common ways of writing a position', () {
    expect(find("I'm at 46.8721,-113.9940, come here"), [(46.8721, -113.994)]);
    expect(find('46.87212, -113.99400'), [(46.87212, -113.994)]);
    expect(find('camp 46.872 -113.994'), [(46.872, -113.994)]);
    expect(find('geo:46.8721,-113.9940'), [(46.8721, -113.994)]);
    expect(find('46.8721N 113.9940W'), [(46.8721, -113.994)]);
    expect(find('33.8688° S, 151.2093° E'), [(-33.8688, 151.2093)]);
  });

  test('ignores numbers that are not places', () {
    expect(find('version 1.2.3 and 4.5'), isEmpty);
    expect(find('costs 12.50, 13.75'), isEmpty);
    expect(find('ping 12.3, 45.6'), isEmpty, reason: 'needs 3 decimals');
    expect(find('ip 192.168.1.10'), isEmpty);
    expect(find('99.1234, 10.1234'), isEmpty, reason: 'latitude out of range');
    expect(find('0.000, 0.000'), isEmpty);
    expect(find('-46.872 S, 113.994 W'), isEmpty, reason: 'sign and letter mixed');
  });

  test('keeps order, drops repeats, stops at the limit', () {
    expect(find('a 1.111,2.222 b 3.333,4.444 a again 1.111,2.222 c 5.555,6.666 d 7.777,8.888'), [
      (1.111, 2.222),
      (3.333, 4.444),
      (5.555, 6.666),
    ]);
  });

  test('finds the position inside a waypoint message', () {
    expect(find('[WP a1b2 camp] Lake · 46.87212,-113.99400 · by the boats'), [(46.87212, -113.994)]);
  });
}
