import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/data/mentions.dart';
import 'package:ghostwave_app/src/data/message_refs.dart';

void main() {
  const name = 'Base Camp';
  bool hit(String text, {String ownName = name, Set<String> refs = const {}}) =>
      mentionsMe(text, ownName: ownName, ownRefs: refs);

  test('finds the name as a word or with @, ignoring case', () {
    expect(hit('@base camp you there?'), isTrue);
    expect(hit('heading to Base Camp now'), isTrue);
    expect(hit('BASE CAMP, copy'), isTrue);
    expect(hit('(base camp)'), isTrue);
  });

  test('does not find the name inside another word', () {
    expect(hit('base campfire tonight'), isFalse);
    expect(hit('xbase camp'), isFalse);
    expect(hit('nothing here'), isFalse);
  });

  test('a reply to one of my messages counts; to anyone else it does not', () {
    final mine = messageRef(0x11223344, 7)!;
    final theirs = messageRef(0x55667788, 7)!;
    expect(hit(encodeReply(mine, 'ok'), refs: {mine}), isTrue);
    expect(hit(encodeReply(theirs, 'ok'), refs: {mine}), isFalse);
    expect(hit(encodeReply(theirs, 'thanks base camp'), refs: {mine}), isTrue);
  });

  test('a blank own name only matches replies', () {
    expect(hit('anything at all', ownName: '  '), isFalse);
  });

  test('names with regex characters are matched literally', () {
    expect(hit('hi a.b', ownName: 'a.b'), isTrue);
    expect(hit('hi axb', ownName: 'a.b'), isFalse);
  });
}
