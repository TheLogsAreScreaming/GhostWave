// The map's coverage legend switches between the last walk's dots and every
// walk binned into squares.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/app/coverage.dart';
import 'package:ghostwave_app/src/app/providers.dart';
import 'package:ghostwave_app/src/link/geo.dart';
import 'package:ghostwave_app/src/ui/map_screen.dart';
import 'package:ghostwave_app/src/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

CoverageWalk _walk(String id, List<LatLon> at, DateTime start) => CoverageWalk(
  id: id,
  dest: 0xCAFE0003,
  startedAt: start,
  intervalS: 30,
  endedAt: start.add(const Duration(minutes: 10)),
  pings: [
    for (final (i, p) in at.indexed)
      CoveragePing(
        n: i + 1,
        clientMsgId: 100 + i,
        pos: p,
        at: start.add(Duration(seconds: 30 * i)),
      ),
  ],
);

void main() {
  setUpAll(() {
    final tmp = Directory.systemTemp.createTempSync('gw_cov_map').path;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => tmp,
    );
  });

  testWidgets('Last walk shows dots; All walks shows squares from every walk', (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final c = ProviderContainer(overrides: [sharedPrefsProvider.overrideWithValue(prefs)]);
    addTearDown(c.dispose);
    final start = DateTime.utc(2026, 12, 1, 9);
    c.read(coverageProvider.notifier).state = CoverageState(
      walks: [
        _walk('new', const [LatLon(46.87, -113.99), LatLon(46.871, -113.99)], start),
        _walk('old', const [LatLon(46.90, -114.00), LatLon(46.92, -114.00)], start.subtract(const Duration(days: 1))),
      ],
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(theme: buildGhostWaveTheme(), home: const MapScreen()),
      ),
    );
    await tester.pump();

    expect(find.text('Coverage: 2 pings'), findsOneWidget);
    expect(find.byType(CircleLayer), findsOneWidget);
    expect(find.byType(PolygonLayer), findsNothing);

    await tester.tap(find.text('All walks'));
    await tester.pump();
    expect(find.byType(PolygonLayer), findsOneWidget);
    expect(find.byType(CircleLayer), findsNothing);
    // the old walk's two pings are 2 km apart; the new walk's are about 110 m
    // apart, in one or two squares
    expect(find.textContaining(RegExp(r'^[34] squares of 150 m')), findsOneWidget);
  });
}
