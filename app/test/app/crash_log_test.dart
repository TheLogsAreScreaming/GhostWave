// The on-device error log: what it keeps, how much, and that it never throws.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/app/crash_log.dart';
import 'package:ghostwave_app/src/ui/error_log_screen.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('gw-crash.'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('records the error, where it happened and what the app was doing', () {
    final log = CrashLog(dir, clock: () => DateTime.utc(2026, 12, 11, 9));
    log.record(
      StateError('no radio'),
      StackTrace.fromString('#0 main (a.dart:1)\n#1 run (b.dart:2)'),
      context: 'during layout',
    );
    final e = log.read().single;
    expect(e.error, 'Bad state: no radio');
    expect(e.stack, '#0 main (a.dart:1)\n#1 run (b.dart:2)');
    expect(e.context, 'during layout');
    expect(e.time, DateTime.utc(2026, 12, 11, 9));
  });

  test('keeps only the newest entries, and shortens long errors and stacks', () {
    final log = CrashLog(dir, maxEntries: 3);
    for (var i = 0; i < 5; i++) {
      log.record('error $i', null);
    }
    expect(log.read().map((e) => e.error), ['error 2', 'error 3', 'error 4']);

    log.record('x' * 5000, StackTrace.fromString(List.generate(100, (i) => '#$i f').join('\n')));
    final last = log.read().last;
    expect(last.error.length, CrashLog.errorChars + 1);
    expect(last.stack.split('\n'), hasLength(CrashLog.stackLines));
  });

  test('a damaged line is skipped; clearing deletes the file', () {
    final log = CrashLog(dir)..record('one', null);
    log.file.writeAsStringSync('not json\n', mode: FileMode.append);
    log.record('two', null);
    expect(log.read().map((e) => e.error), ['one', 'two']);
    log.clear();
    expect(log.file.existsSync(), isFalse);
    expect(log.read(), isEmpty);
  });

  test('recording never throws, even where it cannot write', () {
    final blocked = File('${dir.path}/file')..writeAsStringSync('');
    // the log's folder is a file, so nothing can be written
    expect(() => CrashLog(Directory(blocked.path)).record('x', null), returnsNormally);
  });

  test('the report lists the newest first, with the version', () {
    final log = CrashLog(dir)
      ..record('first', null)
      ..record('second', null);
    final text = log.report(version: '0.1.0-dev.47');
    expect(text, startsWith('GhostWave 0.1.0-dev.47 '));
    expect(text, contains('2 errors recorded'));
    expect(text.indexOf('second'), lessThan(text.indexOf('first')));
  });

  testWidgets('the screen shows the errors, copies them and clears them', (tester) async {
    final log = CrashLog(dir)..record('Bad state: no radio', null);
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [crashLogProvider.overrideWithValue(log)],
        child: const MaterialApp(home: ErrorLogScreen()),
      ),
    );
    await tester.pump();
    expect(find.text('1 error recorded'), findsOneWidget);
    await tester.tap(find.text('Copy'));
    await tester.pump();
    expect(copied, contains('Bad state: no radio'));
    await tester.tap(find.text('Clear'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Clear'));
    await tester.pumpAndSettle();
    expect(find.text('No errors recorded'), findsOneWidget);
    expect(log.read(), isEmpty);
  });
}
