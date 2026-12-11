// Get started: steps tick from the app's own state; the Tools screen lists
// the tools and the checklist hides and comes back.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/app/get_started.dart';
import 'package:ghostwave_app/src/app/mesh_controller.dart';
import 'package:ghostwave_app/src/app/providers.dart';
import 'package:ghostwave_app/src/data/models.dart';
import 'package:ghostwave_app/src/ui/mesh_health_screen.dart';
import 'package:ghostwave_app/src/ui/theme.dart';
import 'package:ghostwave_app/src/ui/tools_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

final at = DateTime(2026, 12, 11, 9);

void main() {
  setUpAll(() {
    final tmp = Directory.systemTemp.createTempSync('gw_tools').path;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => tmp,
    );
  });

  test('each step ticks only from what the app sees', () {
    Set<GetStartedStep> done({
      bool radio = false,
      Map<int, Contact> contacts = const {},
      Map<int, List<ChatMessage>> dms = const {},
      Map<String, List<ChannelMessage>> chan = const {},
      int channels = 0,
      bool backup = false,
    }) => getStartedDone(
      hasRadio: radio,
      contacts: contacts,
      messages: dms,
      channelMessages: chan,
      channelCount: channels,
      backupSaved: backup,
    );

    expect(done(), isEmpty);
    expect(done(radio: true), {GetStartedStep.connect});
    expect(done(contacts: {5: const Contact(nodeId: 5)}), {GetStartedStep.contact});
    expect(
      done(
        dms: {
          5: [ChatMessage(peer: 5, outgoing: false, text: 'hi', at: at)],
        },
      ),
      isEmpty,
      reason: 'a message received is not one sent',
    );
    expect(
      done(
        dms: {
          5: [ChatMessage(peer: 5, outgoing: true, text: 'hi', at: at)],
        },
      ),
      {GetStartedStep.message},
    );
    expect(
      done(
        chan: {
          'crew': [ChannelMessage(channel: 'crew', outgoing: true, text: 'hi', at: at)],
        },
      ),
      {GetStartedStep.message},
    );
    expect(done(channels: 1), {GetStartedStep.channel});
    expect(done(backup: true), {GetStartedStep.backup});
  });

  Future<ProviderContainer> pump(WidgetTester tester, Map<String, Object> prefs) async {
    tester.view.physicalSize = const Size(900, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues(prefs);
    final p = await SharedPreferences.getInstance();
    final c = ProviderContainer(overrides: [sharedPrefsProvider.overrideWithValue(p)]);
    addTearDown(c.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(theme: buildGhostWaveTheme(), home: const ToolsScreen()),
      ),
    );
    await tester.pump();
    return c;
  }

  testWidgets('the checklist counts, hides, remembers, and comes back', (tester) async {
    final c = await pump(tester, {'backup_saved_once': true});
    expect(find.text('Get started'), findsOneWidget);
    expect(find.text('1 of 5 done'), findsOneWidget);
    expect(find.text('Scan their QR code, or add a node heard nearby.'), findsOneWidget);

    c.read(meshProvider.notifier).state = c.read(meshProvider).copyWith(contacts: {5: const Contact(nodeId: 5)});
    await tester.pump();
    expect(find.text('2 of 5 done'), findsOneWidget);
    expect(
      find.text('Scan their QR code, or add a node heard nearby.'),
      findsNothing,
      reason: 'done steps drop the hint',
    );

    await tester.tap(find.text('Hide'));
    await tester.pump();
    expect(find.text('Get started'), findsNothing);
    expect(c.read(sharedPrefsProvider).getBool('get_started_hidden'), isTrue);
    await tester.tap(find.text('Show the Get started checklist'));
    await tester.pump();
    expect(find.text('Get started'), findsOneWidget);
  });

  testWidgets('every tool is listed and opens its screen', (tester) async {
    await pump(tester, {'get_started_hidden': true});
    for (final t in [
      'Mesh health',
      'Field tests',
      'Coverage walk',
      'Trip and check-ins',
      'Waypoints',
      'Offline maps',
      'SARNEG code words',
      'Timeline',
      'Node journal',
      'Backup and restore',
      'Error log',
    ]) {
      expect(find.text(t), findsOneWidget, reason: t);
    }
    await tester.tap(find.text('Mesh health'));
    await tester.pumpAndSettle();
    expect(find.byType(MeshHealthScreen), findsOneWidget);
  });
}
