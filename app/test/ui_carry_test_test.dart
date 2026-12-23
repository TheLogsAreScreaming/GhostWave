// Carry test screens: listed with the other field tests, the result is in
// words (never an icon or colour alone), the gap button is labelled for what
// it does, and the result still fits at 200% text size on a narrow phone.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/app/carry_test_controller.dart';
import 'package:ghostwave_app/src/app/field_reports_controller.dart';
import 'package:ghostwave_app/src/app/mesh_controller.dart';
import 'package:ghostwave_app/src/data/carry_test.dart';
import 'package:ghostwave_app/src/data/models.dart';
import 'package:ghostwave_app/src/ui/carry_test_screen.dart';
import 'package:ghostwave_app/src/ui/field_tools_screen.dart';
import 'package:ghostwave_app/src/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:ghostwave_app/src/app/providers.dart';

const int sam = 0xCAFE0002;

DateTime at(int h, int m, [int s = 0]) => DateTime(2026, 11, 20, h, m, s);

CarryTest linked() => CarryTest.start(
  peer: sam,
  peerName: 'Sam',
  now: at(14, 20),
).pingAnswered(at(14, 21), forwardDbm: -97, reverseDbm: -104);

CarryTest sent() => linked()
    .pingMissed(at(14, 32), CarryGapSign.noAnswer)
    .sent(clientMsgId: 77, text: 'Carry test 14:32', now: at(14, 32, 1));

CarryTest carried() => sent().observed(
  ChatMessage(
    peer: sam,
    outgoing: true,
    text: 'Carry test 14:32',
    at: at(14, 32, 1),
    state: MsgState.delivered,
    clientMsgId: 77,
    journey: [JourneyStep(JourneyKind.heldByRadio, at(14, 32, 2)), JourneyStep(JourneyKind.delivered, at(14, 44))],
  ),
  at(14, 44),
);

void main() {
  late ProviderContainer container;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    container = ProviderContainer(
      overrides: [sharedPrefsProvider.overrideWithValue(prefs), clockProvider.overrideWithValue(() => at(15, 0))],
    );
  });

  String save(CarryTest t) {
    final reports = container.read(fieldReportsProvider.notifier);
    final r = reports.start(name: carryReportName(t.peerName), now: t.startedAt)!;
    reports.update(withCarryTest(r, t));
    return r.id;
  }

  /// A tall window, so the whole list is built and can be read at once.
  void tall(WidgetTester tester) {
    tester.view.physicalSize = const Size(600, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  Future<void> show(WidgetTester tester, Widget home, {double textScale = 1}) => tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: buildGhostWaveTheme(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: home,
      ),
    ),
  );

  /// Takes the screens down inside the test, so their timers are cancelled.
  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    container.dispose();
    await tester.pump();
  }

  testWidgets('a saved carry test is listed with its result and opens its own screen', (tester) async {
    tall(tester);
    save(carried());
    await show(tester, const FieldToolsScreen());
    await tester.pump();
    expect(find.text('Carry test'), findsOneWidget, reason: 'the entry that starts one');
    expect(find.text('Carry test with Sam'), findsOneWidget);
    expect(find.textContaining('Carried across a 12 min gap'), findsOneWidget);

    await tester.tap(find.text('Carry test with Sam'));
    await tester.pumpAndSettle();
    expect(find.text('Carried across a 12 min gap'), findsNWidgets(2), reason: 'the headline and the result step');
    expect(find.text('Sent at 14:32 while Sam did not answer, delivered at 14:44.'), findsOneWidget);
    expect(find.text('Your radio reported that it was keeping the message until it heard Sam.'), findsOneWidget);
    expect(find.text('Cancel test'), findsNothing, reason: 'a finished test has nothing to cancel');
    expect(find.text("It's out of reach now"), findsNothing);
    await close(tester);
  });

  testWidgets('every step shows its state as a word', (tester) async {
    tall(tester);
    final id = save(sent());
    await show(tester, CarryTestScreen(reportId: id));
    await tester.pump();
    expect(find.text('Not delivered yet'), findsOneWidget);
    expect(find.text('Done'), findsNWidgets(3));
    expect(find.text('Now'), findsOneWidget);
    expect(find.text('To do'), findsOneWidget);
    expect(find.text('4. Bring Sam back'), findsOneWidget);
    expect(find.text('28 min since the first unanswered ping.'), findsOneWidget);
    // the message is not in this phone's chat, and the screen says so
    expect(find.textContaining('The test message is no longer in the chat'), findsOneWidget);
    expect(find.text('Cancel test'), findsOneWidget);
    await close(tester);
  });

  testWidgets('waiting for the gap: the skip button says what it does and the gap still needs a failed ping', (
    tester,
  ) async {
    final id = save(linked());
    await show(tester, CarryTestScreen(reportId: id));
    await tester.pump();
    await tester.pump();
    expect(find.text('Waiting for the gap'), findsOneWidget);
    expect(find.text("It's out of reach now"), findsOneWidget);
    expect(find.textContaining('Only then is the gap confirmed'), findsOneWidget);
    expect(find.text('Sam heard your ping at -97 dBm, good.'), findsOneWidget);

    // no radio is connected here: the press cannot confirm a gap by itself
    await tester.tap(find.text("It's out of reach now"));
    await tester.pump();
    await tester.pump();
    expect(carryTestOf(container.read(fieldReportsProvider).byId(id)!)!.phase, CarryPhase.waitingForGap);
    expect(find.textContaining('Ping not sent'), findsOneWidget);
    await close(tester);
  });

  testWidgets('cancel asks first, then saves the test as cancelled', (tester) async {
    tall(tester);
    final id = save(linked());
    await show(tester, CarryTestScreen(reportId: id));
    await tester.pump();
    await tester.tap(find.text('Cancel test'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Keep'));
    await tester.pumpAndSettle();
    expect(carryTestOf(container.read(fieldReportsProvider).byId(id)!)!.finished, isFalse);

    await tester.tap(find.text('Cancel test'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Cancel test'));
    await tester.pumpAndSettle();
    expect(carryTestOf(container.read(fieldReportsProvider).byId(id)!)!.outcome, CarryOutcome.cancelled);
    expect(find.text('Cancelled'), findsNWidgets(2));
    expect(find.text('Not reached'), findsNWidgets(3));
    expect(container.read(carryTestProvider).activeId, isNull);
    await close(tester);
  });

  testWidgets('the start screen explains the test and needs a radio and a contact', (tester) async {
    await show(tester, const CarryTestStartScreen());
    await tester.pump();
    expect(find.textContaining('This test transmits'), findsOneWidget);
    expect(find.text('Not connected. Connect to a radio to start.'), findsOneWidget);
    expect(find.text('No contacts yet. Add the other radio as a contact first.'), findsOneWidget);
    await close(tester);
  });

  for (final (name, make) in [('result', carried), ('waiting for the gap', linked), ('waiting for delivery', sent)]) {
    testWidgets('$name fits a narrow phone at 200% text size', (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final id = save(make());
      await show(tester, CarryTestScreen(reportId: id), textScale: 2);
      await tester.pump();
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tester.drag(find.byType(ListView), const Offset(0, -2000));
      await tester.pump();
      expect(tester.takeException(), isNull);
      // nothing is cut off with an ellipsis
      for (final t in tester.widgetList<Text>(find.byType(Text))) {
        expect(t.overflow, isNot(TextOverflow.ellipsis));
        expect(t.maxLines, isNull);
      }
      await close(tester);
    });
  }

  testWidgets('the field tests list fits at 200% text size with a carry test in it', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    save(carried());
    await show(tester, const FieldToolsScreen(), textScale: 2);
    await tester.pump();
    expect(tester.takeException(), isNull);
    await close(tester);
  });

  testWidgets('the result is one screen reader stop per step, with the state in it', (tester) async {
    tall(tester);
    final handle = tester.ensureSemantics();
    final id = save(carried());
    await show(tester, CarryTestScreen(reportId: id));
    await tester.pump();
    expect(
      find.bySemanticsLabel(RegExp(r'^1\. Check the link to Sam\nDone\nSam answered a ping at 14:21\.$')),
      findsOneWidget,
    );
    expect(find.bySemanticsLabel(RegExp(r'^5\. Result\nDone\nCarried across a 12 min gap$')), findsOneWidget);
    handle.dispose();
    await close(tester);
  });
}
