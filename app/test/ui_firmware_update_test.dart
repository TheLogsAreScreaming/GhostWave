// The firmware update screen: every state fits 200% text on a small phone,
// installing asks first, and a running update is not left by accident.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/app/firmware_updater.dart';
import 'package:ghostwave_app/src/app/providers.dart';
import 'package:ghostwave_app/src/data/firmware_update.dart';
import 'package:ghostwave_app/src/ui/firmware_update_screen.dart';
import 'package:ghostwave_app/src/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

final rel = FirmwareRelease(
  board: 'heltec_v3',
  version: '0.1.0-dev.23',
  tag: 'fw-heltec_v3-v0.1.0-dev.23+build.bbbbbbbbbbbb',
  fileName: 'x-installer.zip',
  url: Uri.parse('https://example.org/x.zip'),
  size: 600000,
  pageUrl: Uri.parse('https://example.org/'),
);

/// Holds one state and records what the screen asks for.
class FixedController extends FirmwareUpdateController {
  FixedController(this.initial);

  final FirmwareUpdateState initial;
  int installs = 0, cancels = 0, checks = 0;

  @override
  FirmwareUpdateState build() => initial;

  @override
  Future<void> check() async => checks++;

  @override
  Future<void> install(FirmwareRelease release) async => installs++;

  @override
  void cancel() => cancels++;
}

Future<FixedController> show(WidgetTester tester, FirmwareUpdateState s, {double scale = 1}) async {
  tester.view.physicalSize = const Size(320, 568);
  tester.view.devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final ctl = FixedController(s);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [sharedPrefsProvider.overrideWithValue(prefs), firmwareUpdateProvider.overrideWith(() => ctl)],
      child: MaterialApp(theme: buildGhostWaveTheme(), home: const FirmwareUpdateScreen()),
    ),
  );
  await tester.pump();
  return ctl;
}

void main() {
  final states = <FirmwareUpdateState>[
    const FirmwareChecking(),
    FirmwareUpToDate('0.1.0-dev.23', rel),
    FirmwareAvailable('0.1.0-dev.22', rel),
    FirmwareDownloading(rel, 300000, 600000),
    FirmwareSending(rel, 200000, 850000, const Duration(seconds: 70)),
    FirmwareRestarting(rel),
    const FirmwareUpdated('0.1.0-dev.23'),
    FirmwareWentBack('0.1.0-dev.22', rel),
    FirmwareUpdateFailed(
      'The radio refused the update: the battery is too low to update: charge it first.',
      release: rel,
    ),
    const FirmwareUpdateFailed('The radio took the update but has not reconnected yet.', afterSend: true),
  ];

  testWidgets('every state lays out at 200% text on a small phone', (tester) async {
    for (final s in states) {
      await show(tester, s, scale: 2);
      expect(tester.takeException(), isNull, reason: '${s.runtimeType} overflows');
      expect(find.text('Update firmware'), findsOneWidget);
    }
  });

  testWidgets('installing asks first and says what is kept and what happens on failure', (tester) async {
    final ctl = await show(tester, FirmwareAvailable('0.1.0-dev.22', rel));
    expect(find.text('Firmware 0.1.0-dev.23 is available'), findsOneWidget);
    await tester.tap(find.text('Download and install'));
    await tester.pumpAndSettle();
    expect(ctl.installs, 0);
    expect(find.textContaining('goes back to the one it has now'), findsOneWidget);
    expect(find.textContaining('Contacts, channels, keys and settings are kept'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(ctl.installs, 0);
    await tester.tap(find.text('Download and install'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Install'));
    await tester.pumpAndSettle();
    expect(ctl.installs, 1);
  });

  testWidgets('sending shows progress and time left, and Stop cancels', (tester) async {
    final ctl = await show(tester, FirmwareSending(rel, 200000, 850000, const Duration(seconds: 70)));
    expect(find.textContaining('23% sent'), findsOneWidget);
    expect(find.textContaining('about 4 min left'), findsOneWidget);
    await tester.tap(find.text('Stop'));
    expect(ctl.cancels, 1);
  });

  testWidgets('a fallback to the old firmware is said plainly', (tester) async {
    await show(tester, FirmwareWentBack('0.1.0-dev.22', rel));
    expect(find.text('The radio went back to 0.1.0-dev.22'), findsOneWidget);
    expect(find.textContaining('Nothing was lost'), findsOneWidget);
  });

  testWidgets('no Stop once the radio is restarting', (tester) async {
    await show(tester, FirmwareRestarting(rel));
    expect(find.text('Stop'), findsNothing);
    expect(find.textContaining('Do not unplug it'), findsOneWidget);
  });
}
