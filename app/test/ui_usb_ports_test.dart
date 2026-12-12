// The USB radio picker: the Connect screen offers it only where USB serial
// works, it lists radio-like ports first, and tapping one saves and opens it.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/app/providers.dart';
import 'package:ghostwave_app/src/link/usb_serial.dart';
import 'package:ghostwave_app/src/ui/connect_screen.dart';
import 'package:ghostwave_app/src/ui/theme.dart';
import 'package:ghostwave_app/src/ui/usb_ports_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'link/fake_node.dart';
import 'link/usb_serial_test.dart' show FakePorts;

Future<SharedPreferences> _prefs() async {
  SharedPreferences.setMockInitialValues({});
  return SharedPreferences.getInstance();
}

Future<void> _pump(WidgetTester tester, Widget home, {required SharedPreferences prefs, SerialPorts? ports}) async {
  tester.view.physicalSize = const Size(412, 892);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [sharedPrefsProvider.overrideWithValue(prefs), serialPortsProvider.overrideWithValue(ports)],
      child: MaterialApp(theme: buildGhostWaveTheme(), home: home),
    ),
  );
  await tester.pump();
  await tester.pump();
}

void main() {
  testWidgets('the Connect screen offers USB only where it works', (tester) async {
    final prefs = await _prefs();
    await _pump(tester, const ConnectScreen(), prefs: prefs);
    expect(find.text('Connect with a USB cable'), findsNothing);

    await _pump(tester, const ConnectScreen(), prefs: prefs, ports: FakePorts(FakeNode()));
    expect(find.text('Connect with a USB cable'), findsOneWidget);
    await tester.tap(find.text('Connect with a USB cable'));
    await tester.pumpAndSettle();
    expect(find.byType(UsbPortsScreen), findsOneWidget);
  });

  testWidgets('lists the radio, hides other ports, and connects on a tap', (tester) async {
    final prefs = await _prefs();
    final ports = FakePorts(FakeNode());
    await _pump(tester, const UsbPortsScreen(), prefs: prefs, ports: ports);
    expect(find.text('CP2102'), findsOneWidget);
    expect(find.textContaining('10c4:ea60'), findsOneWidget);
    expect(find.textContaining('Bluetooth-Incoming-Port'), findsNothing);
    expect(find.text('Show other ports (1)'), findsOneWidget);
    await tester.tap(find.text('Show other ports (1)'));
    await tester.pump();
    expect(find.textContaining('Bluetooth-Incoming-Port'), findsOneWidget);

    await tester.tap(find.text('CP2102'));
    await tester.pump();
    await tester.pump();
    expect(prefs.getString('node_address'), 'usb:/dev/cu.usbserial-0001|CP2102');
    expect(ports.opened, ['/dev/cu.usbserial-0001']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('nothing plugged in says what to check', (tester) async {
    final prefs = await _prefs();
    final ports = FakePorts(FakeNode())..plugged = false;
    await _pump(tester, const UsbPortsScreen(), prefs: prefs, ports: ports);
    expect(find.text('No USB radio found'), findsOneWidget);
    expect(find.textContaining('carries data'), findsOneWidget);
  });
}
