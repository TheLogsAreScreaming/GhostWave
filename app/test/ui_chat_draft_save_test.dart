// Typing in a chat saves the draft once typing pauses, when the chat is left,
// or when the app goes to the background; not on every keystroke.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/app/mesh_controller.dart';
import 'package:ghostwave_app/src/app/providers.dart';
import 'package:ghostwave_app/src/data/models.dart';
import 'package:ghostwave_app/src/ui/chat_screen.dart';
import 'package:ghostwave_app/src/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

const int me = 0x11223344, bob = 0x0B0B0B0B;

/// Counts draft saves.
class CountingMesh extends MeshController {
  int saves = 0;

  @override
  MeshState build() => const MeshState(
    nodeId: me,
    contacts: {bob: Contact(nodeId: bob, name: 'bob', pinned: true)},
  );

  @override
  void setDraft(int peer, String text) {
    saves++;
    super.setDraft(peer, text);
  }
}

void main() {
  late CountingMesh mesh;

  Future<ProviderContainer> pump(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final c = ProviderContainer(
      overrides: [sharedPrefsProvider.overrideWithValue(prefs), meshProvider.overrideWith(() => mesh = CountingMesh())],
    );
    addTearDown(c.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          theme: buildGhostWaveTheme(),
          home: const ChatScreen(peer: bob),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    return c;
  }

  Finder composer() => find.byType(TextField).last;

  testWidgets('saved once after typing pauses, not per keystroke', (tester) async {
    final c = await pump(tester);
    for (final t in ['h', 'he', 'hel', 'hell', 'hello']) {
      await tester.enterText(composer(), t);
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(mesh.saves, 0);
    await tester.pump(ChatScreen.draftSaveDelay);
    expect(mesh.saves, 1);
    expect(c.read(meshProvider).drafts[bob], 'hello');
    await tester.pump(const Duration(seconds: 1)); // the history's own save
  });

  testWidgets('leaving the chat saves what was typed at once', (tester) async {
    final c = await pump(tester);
    await tester.enterText(composer(), 'on my way');
    await tester.pumpWidget(const SizedBox());
    expect(mesh.saves, 1);
    expect(c.read(meshProvider).drafts[bob], 'on my way');
  });

  testWidgets('going to the background saves what was typed at once', (tester) async {
    final c = await pump(tester);
    await tester.enterText(composer(), 'camp at 5');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    expect(c.read(meshProvider).drafts[bob], 'camp at 5');
    expect(mesh.saves, 1, reason: 'nothing waiting after the first save');
    for (final st in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      tester.binding.handleAppLifecycleStateChanged(st);
    }
  });
}
