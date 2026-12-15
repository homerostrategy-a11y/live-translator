/// P1b-4: the text and audio rules of `tool/measure.dart`. A hearing is scored against the script in units: each Han
/// character is one, each English word one, each number one and a percent sign one; case, punctuation and spacing do
/// not count, and numbers are compared as values (299.00 is 299), whether written in digits or said in words (English
/// number words, Chinese numerals with or without Arabic digits among them, `百分之` and "percent" as `%`). "OK" is the
/// same word as "okay".
library;

import 'dart:math' as math;
import 'dart:typed_data';

const Map<String, int> _small = {
  'zero': 0, 'one': 1, 'two': 2, 'three': 3, 'four': 4, 'five': 5, 'six': 6, 'seven': 7, 'eight': 8, 'nine': 9,
  'ten': 10, 'eleven': 11, 'twelve': 12, 'thirteen': 13, 'fourteen': 14, 'fifteen': 15, 'sixteen': 16,
  'seventeen': 17, 'eighteen': 18, 'nineteen': 19, 'twenty': 20, 'thirty': 30, 'forty': 40, 'fifty': 50,
  'sixty': 60, 'seventy': 70, 'eighty': 80, 'ninety': 90,
};
const Map<String, int> _ordinals = {
  'first': 1, 'second': 2, 'third': 3, 'fourth': 4, 'fifth': 5, 'sixth': 6, 'seventh': 7, 'eighth': 8, 'ninth': 9,
  'tenth': 10, 'eleventh': 11, 'twelfth': 12, 'thirteenth': 13, 'fourteenth': 14, 'fifteenth': 15,
  'sixteenth': 16, 'seventeenth': 17, 'eighteenth': 18, 'nineteenth': 19, 'twentieth': 20, 'thirtieth': 30,
};
const Map<String, int> _scales = {'hundred': 100, 'thousand': 1000, 'million': 1000000};
const String _zhDigits = '零〇一二两三四五六七八九';
const Map<String, int> _zhUnits = {'十': 10, '百': 100, '千': 1000, '万': 10000, '亿': 100000000};

/// The value of a run of Chinese numerals, Arabic digits among them: 三百八十 = 380, 十七 = 17, 两 = 2, 8千 = 8000,
/// 2万5 = 25000; a lone digit after a unit of a hundred or more, with no 零 between, is a tenth of that unit: 三百八 =
/// 380, 一百五 = 150 (as the app's `figures.dart` reads them); a trailing number of more than one digit adds
/// (1万2000 = 12000; fix round 2, point 18); a unit with no digit before it is one of it (十 = 10, and 百 in 百分之百
/// = 100). Digits said one by one (一一零) are read one by one (110). [scoreUnits] leaves a run of unit characters
/// with no digit at all (千万, 万, a lone 十) as characters.
num zhValue(String run) {
  final parts = [for (final m in RegExp(r'\d+(?:\.\d+)?|.').allMatches(run)) m[0]!];
  num value(String c) => RegExp(r'^\d').hasMatch(c) ? num.parse(c) : _digit(c);
  if (!parts.any(_zhUnits.containsKey)) return num.parse(parts.map((c) => '${value(c)}').join());
  num total = 0, section = 0;
  num? number;
  var (last, zero, lone) = (0, false, false);
  for (final c in parts) {
    final unit = _zhUnits[c];
    if (unit == null) {
      if (c == '零' || c == '〇') {
        zero = true;
      } else {
        number = value(c);
        lone = c.length == 1;
      }
    } else if (unit >= 10000) {
      total += (section + (number ?? 0)) * unit;
      (section, number, last, zero) = (0, null, unit, false);
    } else {
      section += (number ?? 1) * unit;
      (number, last, zero) = (null, unit, false);
    }
  }
  if (number != null && lone && last >= 100 && !zero) number = number * last / 10;
  final v = total + section + (number ?? 0);
  return v % 1 == 0 ? v.toInt() : v;
}

int _digit(String c) => c == '〇' ? 0 : (c == '两' ? 2 : '零一二三四五六七八九'.indexOf(c));

/// A number as one unit, by its value as written (fix round 2, point 11: not through a double): 299.00 is 299, 2.50
/// is 2.5, 007 is 7, and 9007199254740993.00 is 9007199254740993.
String _byValue(String n) {
  final [whole, ...rest] = n.split('.');
  final w = whole.replaceFirst(RegExp(r'^0+(?=\d)'), ''), f = rest.join().replaceFirst(RegExp(r'0+$'), '');
  return f.isEmpty ? w : '$w.$f';
}

/// English number words in [words] as one number each: "four thousand five hundred" = 4500, "twenty-five" (split
/// before) = 25, "two hundred and ninety nine" = 299, "twentieth" = 20, "a" is not a number.
List<String> _englishNumbers(List<String> words) {
  final out = <String>[];
  var (total, current, inRun) = (0, 0, false);
  void flush() {
    if (inRun) out.add('${total + current}');
    (total, current, inRun) = (0, 0, false);
  }

  for (final (i, w) in words.indexed) {
    final small = _small[w], scale = _scales[w], ordinal = _ordinals[w];
    final next = i + 1 < words.length ? words[i + 1] : '';
    if (w == 'and' && inRun && current % 100 == 0 && current + total > 0 && _small.containsKey(next)) {
      continue; // two hundred and ninety nine
    }
    if (small != null) {
      if (inRun && current % 100 != 0 && current % 10 == 0 && small < 10) {
        current += small; // twenty one
      } else if (inRun && current % 100 == 0 && current > 0 && small < 100) {
        current += small; // five hundred twenty
      } else if (inRun && current == 0 && total > 0) {
        current = small; // four thousand five
      } else {
        flush();
        current = small;
      }
      inRun = true;
    } else if (scale != null && inRun) {
      if (scale == 100) {
        current *= 100;
      } else {
        total += current * scale;
        current = 0;
      }
    } else if (ordinal != null) {
      if (inRun && current % 10 == 0 && ordinal < 10) {
        current += ordinal; // twenty first
      } else {
        flush();
        current = ordinal;
        inRun = true;
      }
      flush();
    } else {
      flush();
      out.add(w);
    }
  }
  flush();
  return out;
}

/// The units of [text], in order, for scoring a hearing against its script.
List<String> scoreUnits(String text) {
  var t = text.toLowerCase().replaceAll('’', "'");
  t = t.replaceAllMapped(RegExp(r'(\d),(\d{3})'), (m) => '${m[1]}${m[2]}');
  const numeral = '(?:\\d+(?:\\.\\d+)?|[$_zhDigits十百千万亿])+';
  t = t.replaceAllMapped(RegExp('百分之($numeral)'), (m) => ' ${zhValue(m[1]!)} % ');
  // A run with a Chinese numeral in it is one number; a run of unit characters with no digit (千万, 万, a lone 十:
  // fix round 2, point 18) stays characters.
  t = t.replaceAllMapped(RegExp(numeral), (m) {
    final run = m[0]!;
    if (!RegExp('[$_zhDigits十百千万亿]').hasMatch(run)) return run;
    if (!RegExp('[\\d$_zhDigits]').hasMatch(run)) return run;
    return ' ${zhValue(run)} ';
  });
  t = t.replaceAllMapped(RegExp(r'(\d+)(?:st|nd|rd|th)\b'), (m) => m[1]!);
  t = t.replaceAll(RegExp(r'\bper\s?cent\b'), ' % ').replaceAll('-', ' ');
  final raw = [
    for (final m in RegExp(r"[㐀-鿿]|[a-z]+(?:'[a-z]+)*|\d+(?:\.\d+)?|%").allMatches(t))
      m[0] == 'ok' ? 'okay' : (RegExp(r'^\d').hasMatch(m[0]!) ? _byValue(m[0]!) : m[0]!),
  ];
  return _englishNumbers(raw);
}

/// The edit distance between two lists of units (substitutions, insertions and deletions, each 1).
int editDistance(List<String> a, List<String> b) {
  var row = List<int>.generate(b.length + 1, (j) => j);
  for (var i = 1; i <= a.length; i++) {
    final next = [i, ...List.filled(b.length, 0)];
    for (var j = 1; j <= b.length; j++) {
      next[j] = math.min(math.min(next[j - 1] + 1, row[j] + 1), row[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1));
    }
    row = next;
  }
  return row[b.length];
}

/// The seconds a voice's [text] needs (the coordinator's rule): 4 characters a second for Chinese, 2.5 words a second
/// for English. A number or a Latin word in Chinese counts as one character; a Han character in English as one word;
/// a number with its ordinal ending (1st, 20th, 20TH: fix round 2, point 19) is one word.
double neededSeconds(String text, {required bool chinese}) {
  final n = RegExp(r"[㐀-鿿]|[A-Za-z]+(?:'[A-Za-z]+)*|\d+(?:[.,]\d+)*(?:st|nd|rd|th)?", caseSensitive: false)
      .allMatches(text)
      .length;
  return n / (chinese ? 4 : 2.5);
}

/// The share of the 100 ms frames of [pcm16] (mono, [rate] Hz) whose RMS level is above -50 dBFS (full scale 32,768);
/// a last frame shorter than 100 ms counts as a frame of its own length. Null without audio.
double? loudShare(Uint8List pcm16, int rate) {
  final s = ByteData.sublistView(pcm16), n = pcm16.length ~/ 2, step = rate ~/ 10;
  if (n == 0) return null;
  var (frames, loud) = (0, 0);
  for (var i = 0; i < n; i += step) {
    final end = math.min(n, i + step);
    var sum = 0.0;
    for (var k = i; k < end; k++) {
      final v = s.getInt16(k * 2, Endian.little);
      sum += v * v;
    }
    frames++;
    if (20 * math.log(math.sqrt(sum / (end - i)) / 32768) / math.ln10 > -50) loud++;
  }
  return loud / frames;
}
