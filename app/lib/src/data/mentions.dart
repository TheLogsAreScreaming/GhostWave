/// Whether a channel message is addressed to this radio.
library;

import 'message_refs.dart';

/// Whether [text] mentions [ownName] or replies to one of [ownRefs].
///
/// A mention is `@name` or the name as a whole word, ignoring case, so
/// "Base" is not found inside "Baseline". A reply counts when its reference
/// is one of this radio's own messages in the channel. A blank [ownName]
/// only matches replies.
bool mentionsMe(String text, {required String ownName, required Set<String> ownRefs}) {
  final parsed = parseMeshText(text);
  if (parsed is ReplyText && ownRefs.contains(parsed.ref)) return true;
  final name = ownName.trim();
  if (name.isEmpty) return false;
  final body = parsed is ReplyText ? parsed.body : text;
  // a word edge is anything that is not a letter, digit or underscore
  final pattern = RegExp(
    '(?<![\\p{L}\\p{N}_])@?${RegExp.escape(name)}(?![\\p{L}\\p{N}_])',
    caseSensitive: false,
    unicode: true,
  );
  return pattern.hasMatch(body);
}
