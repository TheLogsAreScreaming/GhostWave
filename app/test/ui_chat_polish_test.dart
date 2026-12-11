// Chat polish: the connection strip says what's happening (and hides while
// connected), delivery badges read as words, and a chat fits 200% text on a
// small phone with the keyboard open.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/app/providers.dart';
import 'package:ghostwave_app/src/data/models.dart';
import 'package:ghostwave_app/src/link/node_link.dart';
import 'package:ghostwave_app/src/ui/channel_screens.dart';
import 'package:ghostwave_app/src/ui/chat_screen.dart';
import 'package:ghostwave_app/src/ui/connection_strip.dart';
import 'package:ghostwave_app/src/ui/message_bubble.dart';
import 'package:ghostwave_app/src/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('strip wording per link state; nothing while connected', () {
    expect(connectionSummary(null), isNull);
    expect(connectionSummary(const LinkIdle())!.$2, startsWith('Not connected.'));
    expect(connectionSummary(const LinkConnecting('n', 1))!.$2, startsWith('Connecting'));
    expect(connectionSummary(const LinkWaiting('n', 'x', Duration(seconds: 5)))!.$2, contains('Retrying in 5 s'));
    expect(connectionSummary(const LinkNeedsPin('n'))!.$2, contains('PIN'));
    expect(connectionSummary(const LinkFailed('n', 'x'))!.$2, contains('Tap for what to do'));
    for (final s in [const LinkIdle(), const LinkWaiting('n', 'x', Duration.zero), const LinkFailed('n', 'x')]) {
      expect(connectionSummary(s)!.$2, anyOf(contains('wait on this phone'), contains('Tap')));
    }
  });

  Future<void> bubble(WidgetTester tester, MessageBubble b) => tester.pumpWidget(
    MaterialApp(
      theme: buildGhostWaveTheme(),
      home: Scaffold(
        body: Center(child: SizedBox(width: 380, child: b)),
      ),
    ),
  );

  testWidgets('delivery badges are words; partial delivery of a long message is counted', (tester) async {
    final at = DateTime(2026, 11, 12, 9, 30);
    await bubble(tester, MessageBubble(outgoing: true, text: 'hi', at: at, state: MsgState.delivered, onDelete: () {}));
    expect(find.text('delivered'), findsOneWidget);
    await bubble(tester, MessageBubble(outgoing: true, text: 'hi', at: at, state: MsgState.pending, onDelete: () {}));
    expect(find.text('saved on phone'), findsOneWidget);
    await bubble(
      tester,
      MessageBubble(
        outgoing: true,
        text: 'long',
        at: at,
        state: MsgState.sent,
        progress: '2 of 3 delivered',
        onDelete: () {},
      ),
    );
    expect(find.text('2 of 3 delivered'), findsOneWidget);
  });

  testWidgets('incoming messages say how many relays they came through', (tester) async {
    final at = DateTime(2026, 12, 11, 9, 30);
    MessageBubble make(int? relays, {bool outgoing = false}) => MessageBubble(
      outgoing: outgoing,
      text: 'hi',
      at: at,
      state: MsgState.delivered,
      relays: relays,
      onDelete: () {},
    );
    await bubble(tester, make(0));
    expect(find.text(' · direct'), findsOneWidget);
    await bubble(tester, make(1));
    expect(find.text(' · 1 relay'), findsOneWidget);
    await bubble(tester, make(3));
    expect(find.text(' · 3 relays'), findsOneWidget);
    expect(find.byTooltip('Passed through 3 relays on the way here'), findsOneWidget);
    await bubble(tester, make(null));
    expect(find.textContaining('relay'), findsNothing);
    expect(find.textContaining('direct'), findsNothing);
    await bubble(tester, make(2, outgoing: true));
    expect(find.textContaining('relay'), findsNothing, reason: 'only incoming messages carry it');
  });

  testWidgets('a position in the text gets a Show on map button and menu entry', (tester) async {
    final at = DateTime(2026, 11, 12, 9, 30);
    final shown = <(double, double)>[];
    MessageBubble make(String text, {bool map = true}) => MessageBubble(
      outgoing: false,
      text: text,
      at: at,
      state: MsgState.delivered,
      onDelete: () {},
      onShowOnMap: map ? (p) => shown.add((p.lat, p.lon)) : null,
    );

    await bubble(tester, make('meet at 46.8721,-113.9940 at noon'));
    expect(find.text('Show on map'), findsOneWidget);
    expect(tester.getSize(find.widgetWithText(TextButton, 'Show on map')).height, greaterThanOrEqualTo(48));
    await tester.tap(find.text('Show on map'));
    expect(shown, [(46.8721, -113.994)]);

    await tester.longPress(find.textContaining('meet at'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, 'Show on map'));
    await tester.pumpAndSettle();
    expect(shown, hasLength(2));

    await bubble(tester, make('a 1.111,2.222 or b 3.333,4.444'));
    expect(find.text('Show 1.1110, 2.2220 on map'), findsOneWidget);
    expect(find.text('Show 3.3330, 4.4440 on map'), findsOneWidget);

    await bubble(tester, make('no place, version 1.2.3'));
    expect(find.textContaining('on map'), findsNothing);
    await bubble(tester, make('46.8721,-113.9940', map: false));
    expect(find.textContaining('on map'), findsNothing);
  });

  testWidgets('a chat at 200% text on a small phone, keyboard open, offline', (tester) async {
    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1;
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
        child: MaterialApp(theme: buildGhostWaveTheme(), home: const ChatScreen(peer: 0x1A2B3C4D)),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Messages wait on this phone'), findsOneWidget);
    expect(find.byTooltip('Send'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a channel chat at 200% text on a small phone, keyboard open, offline', (tester) async {
    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1;
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
        child: MaterialApp(
          theme: buildGhostWaveTheme(),
          home: const ChannelChatScreen(channel: 'crew'),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
