import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/backup.dart';
import 'widgets.dart';

/// A file name stamp, local time: 20261211-0930.
String exportStamp(DateTime now) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${now.year}${two(now.month)}${two(now.day)}-${two(now.hour)}${two(now.minute)}';
}

/// Asks where to save [text] as [fileName] (or copies it where the phone has
/// no file chooser) and says how it went. [what] names it, for example "GPX".
Future<void> saveTextExport(BuildContext context, WidgetRef ref, String fileName, String text, String what) async {
  final files = ref.read(backupFilesProvider);
  try {
    if (files.supported) {
      if (await files.save(fileName, Uint8List.fromList(utf8.encode(text))) && context.mounted) {
        showSnack(context, 'Saved as $what');
      }
    } else {
      await Clipboard.setData(ClipboardData(text: text));
      if (context.mounted) showSnack(context, '$what copied. Paste it into a file.');
    }
  } on PlatformException catch (e) {
    if (context.mounted) showSnack(context, 'Not exported: ${e.message ?? e.code}');
  }
}
