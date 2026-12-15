import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/turns.dart';

String describe(String text, {String? label, Lang? fallback}) {
  final d = decideLanguage(text, label: label, fallback: fallback);
  return '${d.verdict.name} ${d.lang?.code ?? '-'}';
}

void main() {
  group('The language of a sentence', () {
    test('plain English and plain Mandarin are decided by their script', () {
      expect(describe('Can you deliver them by Friday?', label: 'zh'), 'decided en');
      expect(describe('每件的价格是四十五元。', label: 'en'), 'decided zh');
      expect(describe('好的。'), 'decided zh');
      expect(describe('OK.'), 'decided en');
    });

    test('a mixed sentence is weighed in words against Han characters', () {
      expect(describe('我要买Microsoft Surface'), 'decided zh');
      expect(describe('Please call 王小明 tomorrow morning.'), 'decided en');
      expect(describe('我们用WeChat联系吧。'), 'decided zh');
    });

    test('a tie goes to the recognizer label, then to the sentence before', () {
      expect(describe('没事没事 no no no okay', label: 'zh'), 'decided zh');
      expect(describe('没事没事 no no no okay', label: 'en'), 'decided en');
      expect(describe('200', fallback: Lang.zh), 'decided zh');
      expect(describe('200'), 'decided en');
    });

    test('other scripts and other labels are outside the pair', () {
      expect(describe('สวัสดีครับ', label: 'th'), 'offPair -');
      expect(describe('안녕하세요'), 'offPair -');
      expect(describe('ありがとうございます'), 'offPair -');
      expect(describe('Dziękuję bardzo.'), 'offPair -');
      expect(describe('nihän päällin?'), 'offPair -');
      expect(describe('mai pen rai', label: 'th'), 'offPair -');
      // English words win over a wrong label.
      expect(describe('Thank you for the coffee.', label: 'th'), 'decided en');
    });

    test('sound tags and punctuation are no speech', () {
      expect(describe('[noise]'), 'empty -');
      expect(describe('(laughter)'), 'empty -');
      expect(describe('♪ ♪'), 'empty -');
      expect(describe('。。。'), 'empty -');
      expect(describe(''), 'empty -');
    });

    test('labels are read in their usual spellings', () {
      expect(['en-US', 'English', 'cmn', 'zh_CN', 'yue', 'Mandarin', 'auto', 'th', null].map(normalizeLabel),
          ['en', 'en', 'zh', 'zh', 'zh', 'zh', null, 'th', null]);
    });
  });

  // Codex (b) of the diff check of fix round 1: 𠮷 (U+20BB7, Extension B) is a Han character too.
  test('a character of every CJK ideograph block is Han, for the language decision as for the voice meter', () {
    const han = [0x3400, 0x4DBF, 0x4E00, 0x9FFF, 0xF900, 0xFA11, 0xFAFF, 0x20000, 0x20BB7, 0x2A6DF, 0x2A700,
        0x2B740, 0x2CEB0, 0x2EBF0, 0x2F800, 0x2FA1F, 0x30000, 0x3134F, 0x31350, 0x323AF];
    const notHan = [0x41, 0x3042, 0x33FF, 0x4DC0, 0xA000, 0xAC00, 0xF8FF, 0xFB00, 0x1F600, 0x1FFFF, 0x323B0];
    expect([for (final r in han) if (!isHan(r)) r.toRadixString(16)], isEmpty);
    expect([for (final r in notHan) if (isHan(r)) r.toRadixString(16)], isEmpty);
    expect(describe('𠮷'), 'decided zh');
    expect(describe('𠮷𠮷 OK'), 'decided zh', reason: 'two Han characters against one Latin word');
  });

  group('Figures', () {
    test('digits in the heard text or the translation are marked pending', () {
      expect(textHasFigures('I need 200 units.', null), isTrue);
      expect(textHasFigures('四十五元', '45 yuan'), isTrue);
      expect(textHasFigures('价格是４５元', null), isTrue);
      expect(textHasFigures('No figures here.', '这里没有数字。'), isFalse);
    });
  });
}
