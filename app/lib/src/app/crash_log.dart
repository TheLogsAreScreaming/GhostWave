import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The build's commit, set by CI (empty in local builds).
const String _commit = String.fromEnvironment('GW_COMMIT');

/// One error the app hit: when, what, and where in the code.
class CrashEntry {
  /// Creates an entry.
  const CrashEntry({required this.time, required this.error, required this.stack, this.context = ''});

  /// Reads an entry written by [toJson]; null if the line is damaged.
  static CrashEntry? fromJson(String line) {
    try {
      final m = jsonDecode(line) as Map<String, Object?>;
      return CrashEntry(
        time: DateTime.parse(m['time']! as String),
        error: m['error']! as String,
        stack: (m['stack'] as String?) ?? '',
        context: (m['context'] as String?) ?? '',
      );
    } on Object {
      return null;
    }
  }

  /// When it happened (UTC).
  final DateTime time;

  /// The error, as text.
  final String error;

  /// Where it happened (a stack trace, shortened).
  final String stack;

  /// What the app was doing, when Flutter says (for example "during layout").
  final String context;

  /// One line of JSON.
  String toJson() => jsonEncode({
    'time': time.toUtc().toIso8601String(),
    'error': error,
    if (stack.isNotEmpty) 'stack': stack,
    if (context.isNotEmpty) 'context': context,
  });
}

/// Errors the app hit, kept in one file on this device so a problem can be
/// reported. Nothing here is sent anywhere: the user copies it if they want
/// to share it. Keeps the newest [maxEntries].
class CrashLog {
  /// A log in [dir].
  CrashLog(Directory dir, {this.maxEntries = 30, DateTime Function()? clock})
    : file = File('${dir.path}${Platform.pathSeparator}errors.jsonl'),
      _now = clock ?? DateTime.now;

  /// The file the entries are kept in, one JSON object per line.
  final File file;

  /// How many entries to keep.
  final int maxEntries;

  final DateTime Function() _now;

  /// Longest stack kept per entry, in lines.
  static const int stackLines = 40;

  /// Longest error text kept per entry, in characters.
  static const int errorChars = 2000;

  /// Records [error]. Never throws: a failing log must not cause a second error.
  void record(Object error, StackTrace? stack, {String context = ''}) {
    try {
      var text = error.toString();
      if (text.length > errorChars) text = '${text.substring(0, errorChars)}…';
      final lines = (stack?.toString() ?? '').split('\n').where((l) => l.trim().isNotEmpty).toList();
      final entry = CrashEntry(time: _now(), error: text, stack: lines.take(stackLines).join('\n'), context: context);
      file.parent.createSync(recursive: true);
      final kept = file.existsSync() ? file.readAsLinesSync().where((l) => l.isNotEmpty).toList() : <String>[];
      kept.add(entry.toJson());
      final start = kept.length > maxEntries ? kept.length - maxEntries : 0;
      file.writeAsStringSync('${kept.sublist(start).join('\n')}\n', flush: true);
    } on Object {
      // nowhere left to report it
    }
  }

  /// The kept entries, oldest first.
  List<CrashEntry> read() {
    try {
      if (!file.existsSync()) return const [];
      return [
        for (final l in file.readAsLinesSync())
          if (l.isNotEmpty) ?CrashEntry.fromJson(l),
      ];
    } on Object {
      return const [];
    }
  }

  /// Deletes every entry.
  void clear() {
    try {
      if (file.existsSync()) file.deleteSync();
    } on Object {
      // already gone, or not ours to delete
    }
  }

  /// The entries as plain text to paste into a report, newest first, with
  /// the app [version] and the platform.
  String report({String version = ''}) {
    final entries = read().reversed.toList();
    final b = StringBuffer()
      ..writeln(
        'GhostWave ${version.isEmpty ? '' : '$version '}${_commit.isEmpty ? '' : '($_commit) '}'
        'on ${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
      )
      ..writeln('${entries.length} error${entries.length == 1 ? '' : 's'} recorded');
    for (final e in entries) {
      b
        ..writeln()
        ..writeln('${e.time.toUtc().toIso8601String()}${e.context.isEmpty ? '' : ' ${e.context}'}')
        ..writeln(e.error);
      if (e.stack.isNotEmpty) b.writeln(e.stack);
    }
    return b.toString();
  }
}

/// The app's error log; null where there is no file storage (tests).
final crashLogProvider = Provider<CrashLog?>((ref) => null);
