// Saves that keep failing (a full disk) are not silent: after a couple in a
// row the chats list says new messages aren't being saved, and the notice
// goes away once a save works again.
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/app/mesh_controller.dart';
import 'package:ghostwave_app/src/app/providers.dart';
import 'package:ghostwave_app/src/data/mesh_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/history_keys.dart';
import 'mesh_controller_test.dart' show answeringNode, settle;

const int ann = 0xA0000001;

/// A store whose saves can be made to fail, as on a full disk.
class FlakyStore extends MeshStore {
  FlakyStore(super.dir, super.keys);

  bool failing = false;

  @override
  Future<void> save(int nodeId, StoredMesh data) =>
      failing ? Future<void>.error(const FileSystemException('No space left on device')) : super.save(nodeId, data);
}

void main() {
  late Directory dir;
  late FlakyStore store;
  late ProviderContainer c;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('gwapp-savefail.');
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    store = FlakyStore(dir, testHistoryKeys);
    c = ProviderContainer(
      overrides: [sharedPrefsProvider.overrideWithValue(prefs), meshStoreProvider.overrideWithValue(store)],
    );
    c.listen(meshProvider, (_, _) {});
    c.read(nodeLinkProvider).connect(answeringNode());
    await settle();
    // saves from connecting must land before the test starts failing them
    await Future<void>.delayed(const Duration(milliseconds: 500));
    c.read(meshProvider.notifier).flush();
    await store.idle;
    await settle();
  });
  tearDown(() async {
    c.dispose();
    await store.idle;
    for (var i = 0; i < 20 && dir.existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      try {
        await dir.delete(recursive: true);
      } on FileSystemException {
        // a save landed mid-delete; try again
      }
    }
  });

  Future<void> change(String text) async {
    c.read(meshProvider.notifier)
      ..setDraft(ann, text)
      ..flush();
    await store.idle.catchError((Object _) {});
    await settle();
  }

  test('one failure is quiet; repeated failures show the notice; a good save clears it', () async {
    expect(c.read(meshProvider).historyProblem, HistoryProblem.none);
    store.failing = true;
    await change('a');
    expect(c.read(meshProvider).historyProblem, HistoryProblem.none, reason: 'one failure can be passing');
    await change('ab');
    expect(c.read(meshProvider).historyProblem, HistoryProblem.notSaving);
    expect(c.read(meshProvider).drafts[ann], 'ab', reason: 'kept while the app runs');

    store.failing = false;
    await change('abc');
    expect(c.read(meshProvider).historyProblem, HistoryProblem.none);
  });
}
