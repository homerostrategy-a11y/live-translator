// P2b: the scripted call's script (`tool/data/scripted_call.txt`, PLAN-DETAIL "P2b in detail", "The scripted call"),
// read as `tool/compare.dart --script` reads it: the file's lines (`countLost` in `tool/compare_lost.dart`), each
// matched to the call's rows by `scriptWithoutRow`. The expected values are the script's own, counted by hand: 20
// sentences, one per line, English on the odd lines and Mandarin on the even ones, and figures on the 10 lines of
// [translations] below. Fix round 1 of the P2b preparation (`reviews/p2b-prep-decision.md`) added the one-sentence
// check (item A), each character counted (item E), and the figure check against hand-written translations (item D).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/pipeline/figures.dart';

import '../tool/compare_hearings.dart' show Row;
import '../tool/compare_lost.dart';

/// For each line with figures (by its number): the forms a recognizer may write of what was said (the script's own
/// line first), and natural translations, each written by hand. Every heard form is checked against every
/// translation. Times are given as a recognizer or a translator may write them (`7 pm`, `7 PM`, `7 p.m.`, `seven pm`,
/// a bare `7点`, `晚上7点`, `下午7点`), money with each currency word (`yuan`, `RMB`, `元`, `块`) and in words.
const translations = <int, (List<String>, List<String>)>{
  3: (
    ['I want to book a table for eight people.', 'I want to book a table for 8 people.'],
    ['我想订一张八个人的桌子。', '我想订一张8个人的桌子。', '我想订一张8人桌。'],
  ),
  5: (
    ['How about December 19th?', 'How about December 19?', 'How about December nineteenth?'],
    ['12月19号怎么样？', '12月19日怎么样？', '十二月十九号怎么样？'],
  ),
  6: (
    ['可以，7点怎么样？', '可以，七点怎么样？'],
    ['Sure, how about 7?', 'Sure, how about 7 pm?', 'OK, how about 7 PM?', 'OK, how about 7 p.m.?',
      'OK, how about seven pm?', "Sure, how about seven o'clock?", 'Sure, how about 7 in the evening?'],
  ),
  7: (
    ['7 pm works, and the restaurant closes at 10 pm.', '7 PM works, and the restaurant closes at 10 PM.',
      '7 p.m. works, and the restaurant closes at 10 p.m.', 'Seven pm works, and the restaurant closes at ten pm.'],
    ['晚上7点可以，餐厅晚上10点关门。', '晚上七点可以，餐厅十点关门。', '下午7点可以，餐厅晚上10点关门。', '7点可以，餐厅10点关门。'],
  ),
  9: (
    ['The set menu is 128 yuan per person.', 'The set menu is 128 RMB per person.',
      'The set menu is one hundred and twenty-eight yuan per person.'],
    ['套餐每人128元。', '套餐每人128块。', '套餐每人一百二十八元。'],
  ),
  10: (
    ['那八个人一共是1024块。', '那8个人一共是1024元。', '那八个人一共是一千零二十四块。'],
    ['So eight people come to 1024 yuan in total.', 'So for 8 people it is 1,024 yuan in total.',
      'So eight people come to 1,024 RMB in total.'],
  ),
  11: (
    ['Right, and they want a deposit of 200 yuan.', 'Right, and they want a deposit of two hundred yuan.',
      'Right, and they want a deposit of 200 RMB.'],
    ['对，他们还要200元押金。', '对，他们还要两百块押金。', '对，他们还要200块的押金。'],
  ),
  15: (
    ['Please ask them to deliver it by 6 pm.', 'Please ask them to deliver it by 6 PM.',
      'Please ask them to deliver it by 6 p.m.', 'Please ask them to deliver it by six pm.'],
    ['请让他们晚上6点前送到。', '请让他们下午6点前送到。', '请让他们傍晚六点前送到。', '请让他们6点前送到。'],
  ),
  18: (
    ['买25根就够了。', '买二十五根就够了。'],
    ['25 candles will be enough.', 'Buying twenty-five is enough.', 'Twenty-five candles are enough.'],
  ),
  20: (
    ['好，那我们19号晚上见。', '好，那我们十九号晚上见。'],
    ['OK, see you on the evening of the 19th.', 'Great, see you on the 19th in the evening.'],
  ),
};

void main() {
  final lines = File('tool/data/scripted_call.txt').readAsLinesSync();

  test('the reader finds 20 sentences, each with words, and none is held when no row was saved', () {
    expect(lines, hasLength(20));
    final missing = scriptWithoutRow(lines, const []);
    expect([for (final (n, _) in missing) n], [for (var n = 1; n <= 20; n++) n]);
  });

  test('a call that heard every sentence holds them all; one reply left out is the one sentence lost', () {
    List<Row> rows(Iterable<String> texts) =>
        [for (final (i, t) in texts.indexed) {'heard_text': t, 'start_sample': i}];
    expect(scriptWithoutRow(lines, rows(lines)), isEmpty);
    // Line 2, "有空，你说吧。", a short reply: lost, and only it.
    expect(scriptWithoutRow(lines, rows([lines[0], ...lines.skip(2)])), [(2, '有空，你说吧。')]);
  });

  test('one sentence per line: no sentence ends before the line does (fix round 1, item A)', () {
    for (final (i, line) in lines.indexed) {
      expect(line.trimRight().substring(0, line.trimRight().length - 1), isNot(matches(r'[.?!。？！]')),
          reason: 'line ${i + 1}: $line');
    }
  });

  test('English and Mandarin alternate, the Mandarin with full-width punctuation, each said in one breath', () {
    for (final (i, line) in lines.indexed) {
      final han = RegExp(r'[一-鿿]').hasMatch(line), latin = RegExp('[A-Za-z]').hasMatch(line);
      expect((han, latin), i.isEven ? (false, true) : (true, false), reason: 'line ${i + 1}: $line');
      if (han) expect(line, isNot(matches(r'[,.?!:;]')), reason: 'line ${i + 1}: half-width punctuation');
      // One breath: at most 10 words in English; at most 14 characters in Mandarin, each digit and each Han
      // character counted (fix round 1, item E), punctuation not. The app cuts a sentence at 15 s.
      final size = han ? RegExp(r'[一-鿿0-9A-Za-z]').allMatches(line).length : wordList(line).length;
      expect(size, lessThanOrEqualTo(han ? 14 : 10), reason: 'line ${i + 1}: $line');
      expect(line, isNot(startsWith('﻿')));
    }
  });

  test('the figure reader finds figures on the 10 lines that carry them, and on no other', () {
    // By hand: 3 eight people; 5 December 19th; 6 7点; 7 7 pm, 10 pm; 9 128 yuan; 10 八个人, 1024块; 11 200 yuan;
    // 15 6 pm; 18 25根; 20 19号.
    expect({for (final (i, line) in lines.indexed) if (hasFigures(line)) i + 1}, translations.keys.toSet());
  });

  group('A natural translation keeps the figures: no red mark (fix round 1, item D)', () {
    for (final MapEntry(key: n, value: (heard, translated)) in translations.entries) {
      test('line $n', () {
        expect(heard.first, lines[n - 1], reason: "the first heard form is the script's line");
        for (final h in heard) {
          for (final t in translated) {
            final c = checkFigures(h, t);
            expect(c.heard, isNotEmpty, reason: '$h: no figure read');
            expect([c.missing, c.extra], [isEmpty, isEmpty], reason: '$h -> $t: ${c.heard} against ${c.translated}');
          }
        }
      });
    }
    test('line 14 has no figure: its "一个" is an article, which "a" or "one" keeps (fix round 1, item C)', () {
      expect(hasFigures(lines[13]), isFalse);
      for (final t in ['No problem, I will order a chocolate cake.', "No problem, I'll order one chocolate cake."]) {
        expect(checkFigures(lines[13], t).differ, isFalse, reason: t);
      }
      expect(checkFigures(lines[12], '谢谢，你还能订一个蛋糕吗？').differ, isFalse, reason: 'line 13 and its "a cake"');
    });
  });

  test('a changed figure gives a red mark: the check bites (fix round 1, item D)', () {
    // Each translation changes one figure of its line; by hand, what goes missing and what is extra.
    final cases = [
      (lines[2], '我想订一张六个人的桌子。', '8', '6'),
      (lines[4], '12月9号怎么样？', '12/19', '12/9'),
      (lines[6], '晚上7点可以，餐厅晚上11点关门。', '22:00', '23:00'),
      (lines[8], '套餐每人182元。', '128 CNY', '182 CNY'),
      (lines[14], '请让他们晚上8点前送到。', '18:00', '20:00'),
      (lines[17], '35 candles will be enough.', '25', '35'),
    ];
    for (final (heard, translated, missing, extra) in cases) {
      final c = checkFigures(heard, translated);
      expect([c.differ, c.missing, c.extra], [true, [missing], [extra]], reason: '$heard -> $translated');
    }
  });
}
