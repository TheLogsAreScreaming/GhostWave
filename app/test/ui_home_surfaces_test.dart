// Shortcuts and the widget open the right place, and only open it; the widget
// is told the link state. Privacy & data deletes chat history only on confirm.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/main.dart';
import 'package:ghostwave_app/src/app/home_surfaces.dart';
import 'package:ghostwave_app/src/app/mesh_controller.dart';
import 'package:ghostwave_app/src/app/providers.dart';
import 'package:ghostwave_app/src/data/models.dart';
import 'package:ghostwave_app/src/link/contact_card.dart';
import 'package:ghostwave_app/src/ui/privacy_screen.dart';
import 'package:ghostwave_app/src/ui/sos_screen.dart';
import 'package:ghostwave_app/src/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'link/fake_node.dart';

class FakeSurfaces implements HomeSurfacesPlatform {
  final StreamController<LaunchAction> launches = StreamController<LaunchAction>.broadcast();
  final StreamController<String> cards = StreamController<String>.broadcast();
  final List<WidgetText> shown = <WidgetText>[];

  @override
  Stream<LaunchAction> get actions => launches.stream;

  @override
  Stream<String> get cardLinks => cards.stream;

  @override
  Future<void> showOnWidget(WidgetText text) async => shown.add(text);

  SosTileOffer tileAnswer = SosTileOffer.added;
  int tileOffers = 0;

  @override
  bool get hasSosTile => true;

  @override
  Future<SosTileOffer> offerSosTile() async {
    tileOffers++;
    return tileAnswer;
  }
}

Future<FakeSurfaces> _pumpApp(WidgetTester tester) async {
  tester.view.physicalSize = const Size(412, 892);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  SharedPreferences.setMockInitialValues({'node_address': '127.0.0.1:1', 'asked_notifications': true});
  final prefs = await SharedPreferences.getInstance();
  final surfaces = FakeSurfaces();
  final node = FakeNode();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        sharedPrefsProvider.overrideWithValue(prefs),
        transportFactoryProvider.overrideWithValue((_) => node),
        homeSurfacesProvider.overrideWithValue(surfaces),
      ],
      child: const GhostWaveApp(),
    ),
  );
  for (var i = 0; i < 3; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump();
  }
  return surfaces;
}

void main() {
  setUpAll(() {
    // the map's tile cache asks path_provider for a directory
    final tmp = Directory.systemTemp.createTempSync('gw_ui_surfaces').path;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => tmp,
    );
  });

  testWidgets('shortcuts open SOS, Check in and Chats; the widget hears the link', (tester) async {
    final s = await _pumpApp(tester);
    expect(s.shown, isNotEmpty);
    expect(s.shown.last.status, startsWith('Connected to'));

    s.launches.add(LaunchAction.sos);
    await tester.pumpAndSettle();
    expect(find.textContaining('hold for 3 seconds'), findsWidgets, reason: 'the SOS tab, nothing sent');

    s.launches.add(LaunchAction.checkin);
    await tester.pumpAndSettle();
    expect(find.text('Trip & check-ins'), findsWidgets);

    s.launches.add(LaunchAction.chats);
    await tester.pumpAndSettle();
    expect(find.text('Trip & check-ins'), findsNothing, reason: 'the trip page was closed');
    expect(find.text('Chats'), findsWidgets);
  });

  testWidgets('the SOS screen offers the Quick Settings tile and says how it went', (tester) async {
    final s = await _pumpApp(tester);
    s.launches.add(LaunchAction.sos);
    await tester.pumpAndSettle();
    final button = find.text('Add SOS to Quick Settings');
    await tester.scrollUntilVisible(button, 200, scrollable: find.byType(Scrollable).last);
    await tester.drag(find.byType(Scrollable).last, const Offset(0, -300));
    await tester.pumpAndSettle();
    await tester.tap(button);
    await tester.pump();
    await tester.pump();
    expect(s.tileOffers, 1);
    expect(find.textContaining('Added. Pull down'), findsOneWidget);
    expect(find.textContaining('hold for 3 seconds'), findsWidgets, reason: 'offering the tile sends nothing');
  });

  test('tile answers from Android and what the user is told', () {
    expect(sosTileOfferNamed('added'), SosTileOffer.added);
    expect(sosTileOfferNamed('already'), SosTileOffer.already);
    expect(sosTileOfferNamed('declined'), SosTileOffer.declined);
    expect(sosTileOfferNamed('manual'), SosTileOffer.manual);
    expect(sosTileOfferNamed(null), SosTileOffer.manual);
    for (final r in SosTileOffer.values) {
      expect(sosTileOfferMessage(r), isNotEmpty);
    }
    expect(sosTileOfferMessage(SosTileOffer.manual), contains('Edit'));
  });

  test('Android: the SOS tile only the system can bind, and it only opens the SOS screen', () {
    final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
    expect(
      RegExp(r'android:name="\.SosTileService"[^>]*android:permission="android\.permission\.BIND_QUICK_SETTINGS_TILE"')
          .hasMatch(manifest),
      isTrue,
    );
    expect(manifest, contains('android.service.quicksettings.action.QS_TILE'));
    final tile = File('android/app/src/main/kotlin/org/ghostwave/ghostwave_app/SosTileService.kt').readAsStringSync();
    expect(tile, contains('HomeSurfaces.openIntent(this, "sos")'));
    expect(tile, isNot(contains('MethodChannel')), reason: 'the tile cannot reach the radio');
    expect(tile, contains('unlockAndRun'), reason: 'a locked phone asks for the unlock first');
  });

  test('only ghostwave card links of a sane length are taken', () {
    expect(cardLinkOf('card:ghostwave:1a2b3c4d:${'0' * 64}'), 'ghostwave:1a2b3c4d:${'0' * 64}');
    expect(cardLinkOf('card:GhostWave-CH:crew:${'0' * 64}'), 'GhostWave-CH:crew:${'0' * 64}');
    expect(cardLinkOf('card:https://example.com'), isNull);
    expect(cardLinkOf('card:ghostwave:${'a' * 600}'), isNull);
    expect(cardLinkOf('card:'), isNull);
    expect(cardLinkOf('sos'), isNull);
    expect(cardLinkOf(null), isNull);
  });

  testWidgets('a tapped card link asks before adding or joining', (tester) async {
    final s = await _pumpApp(tester);
    final contact = ContactCard(nodeId: 0x0A0B0C0D, ed25519Pub: Uint8List.fromList(List.filled(32, 9)), name: 'Trail');
    s.cards.add(contact.encode());
    await tester.pumpAndSettle();
    expect(find.text('Add contact?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Add contact or channel'), findsOneWidget, reason: 'nothing added; the screen stays');

    final channel = ChannelCard(name: 'crew', psk: Uint8List.fromList(List.filled(32, 3)));
    s.cards.add(channel.encode());
    await tester.pumpAndSettle();
    expect(find.text('Join #crew?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    s.cards.add('ghostwave:not-a-card');
    await tester.pumpAndSettle();
    expect(find.textContaining('Not a GhostWave'), findsOneWidget, reason: 'a bad link only shows an error');
  });

  testWidgets('Privacy & data: delete chat history asks first and keeps contacts', (tester) async {
    tester.view.physicalSize = const Size(412, 2100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final c = ProviderContainer(overrides: [sharedPrefsProvider.overrideWithValue(prefs)]);
    addTearDown(c.dispose);
    final ctl = c.read(meshProvider.notifier);
    await ctl.sendText(1, 'hello');
    c.read(meshProvider.notifier).state = c
        .read(meshProvider)
        .copyWith(contacts: {1: const Contact(nodeId: 1, name: 'Ann')});
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(theme: buildGhostWaveTheme(), home: const PrivacyScreen()),
      ),
    );
    expect(find.text('No accounts, no tracking'), findsOneWidget);
    await tester.tap(find.text('Delete chat history'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(c.read(meshProvider).messages[1], hasLength(1));
    await tester.tap(find.text('Delete chat history'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(c.read(meshProvider).messages, isEmpty);
    expect(c.read(meshProvider).contacts.keys, [1]);
  });
}
