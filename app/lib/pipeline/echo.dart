/// The echo guard, ported from Live Translator 1 (`echo_scrubber.dart`, its opposite-channel
/// check). With the partner's earpiece near the microphone the app's own voice comes back, is
/// heard and is translated again ("Hello, hello" -> "你好，你好" -> "Hello, hello" ..., v1's calls
/// of 2 Dec). A sentence heard in the language of a voice the app played, whose words repeat that
/// voice in order, is dropped before it shows, if it began no later than 1 s after that voice's
/// audio ended: an echo cannot begin after the sound it repeats, and whoever says those words
/// later is a person. Only voice that reached the mixer counts. A sentence that changes a content
/// word, a figure, a figure's order, a negation or a question is kept as well.
library;

import 'clock.dart';
import 'figures.dart';
import 'language.dart';
import 'turns.dart';

class _Played {
  _Played(this.s, this.text, this.startMs) : endMs = startMs;

  final Sentence s;
  final String Function() text;
  final int startMs;

  /// When the audio handed to the output so far has played out, or when the voice was cut.
  int endMs;
}

class EchoGuard {
  EchoGuard(this.clock, {this.tailMs = 1000});

  final Clock clock;

  /// The recognizer can include a little pre-roll before the acoustic onset.
  static const int leadMs = 150;

  /// A sentence that began later than this after a voice's audio ended is not its echo. The same
  /// holds for a short tail of the voice (under 4 Han characters or 3 words).
  final int tailMs;
  final List<_Played> _played = [];

  /// The voice of [s] reached its ear; [text] is what it says so far. The last 32 voices are kept.
  void playing(Sentence s, String Function() text) {
    _played.add(_Played(s, text, clock.nowMs));
    if (_played.length > 32) _played.removeAt(0);
  }

  /// Audio of sentence [id]'s voice went to the output, which now holds [queuedMs] of it, its
  /// pre-roll included: the voice ends when that has played, unless more comes.
  void sounding(String id, int queuedMs) => _end(id, clock.nowMs + queuedMs, false);

  /// The voice of sentence [id] is over now: played out, dropped or stopped.
  void ended(String id) => _end(id, clock.nowMs, true);

  /// When the voice of [s] ended, or will with the audio it has given so far: clock milliseconds.
  int? endOf(Sentence s) => _played.where((p) => p.s == s).lastOrNull?.endMs;

  void _end(String id, int atMs, bool over) {
    for (final p in _played) {
      if (p.s.id == id && (!over || atMs < p.endMs)) p.endMs = atMs;
    }
  }

  /// The sentence whose voice [heard] repeats, or null. [heard] is in [lang] and was spoken from
  /// [startMs] to [endMs]: clock milliseconds, as the voices' times are. A voice whose stream is
  /// still open ended when the audio it gave so far did. Use the onset as well as the end: trailing
  /// recognition silence can make a human reply overlap the first audio of a later voice.
  Sentence? echoOf(String heard, Lang lang, int startMs, int endMs) {
    for (final p in _played.reversed) {
      if (p.s.lang.other != lang || endMs < p.startMs ||
          startMs < p.startMs - leadMs || startMs > p.endMs + tailMs) {
        continue;
      }
      if (isOwnVoice(heard, p.text(), lang)) return p.s;
    }
    return null;
  }
}

/// [heard] repeats [spoken], the app's voice in the same [lang], in order, whole or a stretch of it
/// (v1's `isOppositeEchoOf` and `isEchoOf`). Under 4 Han characters or 3 words as heard it counts
/// only as the end of the voice, and not after a negation in the three characters or two words before
/// it (可以 after 不可以, 发货 after 不要发货 answer it). Each figure is read by figures.dart and compared
/// as one mark, digits or words alike: 四十八块 heard after the voice's 48块 can be its echo, 四十五块 or
/// the 四十八 of 四十八块五毛 cannot, and the figures must come in the voice's order.
bool isOwnVoice(String heard, String spoken, Lang lang) {
  final (mh, ms) = _marked(heard, spoken);
  final h = _norm(mh), s = _norm(ms), said = _norm(heard), cjk = lang == Lang.zh;
  final hc = h.replaceAll(' ', ''), sc = s.replaceAll(' ', '');
  if (hc.isEmpty || sc.isEmpty || hc.length > sc.length + 12) return false;
  if (cjk ? said.replaceAll(' ', '').length < 4 : said.split(' ').length < 3) {
    // Chinese characters are looked at where they stand in the voice: 这个，别发货 holds no 个别.
    final sw = _words(ms), k = cjk ? sc.length - hc.length : sw.length - _words(mh).length;
    final at = [for (var i = 0; i < s.length; i++) if (s[i] != ' ') i];
    for (var j = k - 1; j >= 0 && j >= k - (cjk ? 3 : 2); j--) {
      if (cjk ? _zhNot(s, at[j]) : _plainNegation.hasMatch(sw[j])) return false;
    }
    return cjk ? sc.endsWith(hc) : s == h || s.endsWith(' $h');
  }
  if ((!cjk && _words(heard).length < 3) || _negationDiffers(heard, spoken, cjk: cjk)) return false;
  // Whole figures in the same order: "bus 15 then bus 12" is not an echo of "bus 12 then bus 15".
  final hf = _marks(hc);
  if (hf.isNotEmpty && !_inOrder(hf, _marks(sc), (a, b) => a == b)) return false;
  return cjk ? _cjkEcho(hc, sc) : _englishEcho(_words(mh), _words(ms));
}

/// Each figure of the two texts as one private-use character, the same one for the same figure: 四十八块 and 48块
/// become one mark, 四十五块 another, and so do 15 bags after 15 boxes (the counted word or character is part of
/// it). An article ("one", 一个) stays text; a limit or a negation is left to the words.
(String, String) _marked(String heard, String spoken) {
  final ids = <String, int>{};
  String mark(String t) {
    final b = StringBuffer();
    var at = 0;
    for (final f in readFigures(t)) {
      if (f.soft || f.start < at) continue;
      final noun = f.counted ? _counted(t.substring(f.start, f.end)) : '';
      final id = ids.putIfAbsent(f.key.substring(f.cmp.length + (f.negated ? 1 : 0)) + noun, () => ids.length);
      b.write('${t.substring(at, f.start)} ${String.fromCharCode(0xE000 + id)} ');
      at = f.end;
    }
    return '$b${t.substring(at)}';
  }

  return (mark(heard), mark(spoken));
}

/// A counted figure's word or character, not a trailing 半 (十五箱半 counts 箱); "pcs" is the same as "pieces".
String _counted(String f) => RegExp(r'([a-z]+|[^半])半?$').firstMatch(f.toLowerCase())![1]!.replaceAll('pcs', 'pieces');
bool _isMark(String w) => w.length == 1 && w.codeUnitAt(0) >= 0xE000 && w.codeUnitAt(0) <= 0xF8FF;
List<String> _marks(String t) => [for (final c in t.split('')) if (_isMark(c)) c];

final RegExp _nonWord = RegExp(r'[^\p{L}\p{N}\p{Co}\s]', unicode: true);
final RegExp _nonWordKeepApostrophe = RegExp(r"[^\p{L}\p{N}\p{Co}\s'’]", unicode: true);
final RegExp _spaces = RegExp(r'\s+');

String _norm(String s) => stripNonSpeech(s).toLowerCase().replaceAll(_nonWord, ' ').replaceAll(_spaces, ' ').trim();

String _compact(String s) => _norm(s).replaceAll(' ', '');

List<String> _words(String s) => stripNonSpeech(s)
    .toLowerCase()
    .replaceAll('’', "'")
    .replaceAll(_nonWordKeepApostrophe, ' ')
    .split(_spaces)
    .map((w) => w.replaceAll(RegExp(r"^'+|'+$"), ''))
    .where((w) => w.isNotEmpty)
    .toList();

bool _inOrder<T>(List<T> needle, List<T> haystack, bool Function(T a, T b) same) {
  var at = 0;
  for (final item in needle) {
    while (at < haystack.length && !same(item, haystack[at])) {
      at++;
    }
    if (at++ >= haystack.length) return false;
  }
  return true;
}

final RegExp _enNegation = RegExp(
    r"\b(?:not|no|never|neither|nor|none|nothing|without|cannot|can't|won't|don't|doesn't|didn't|"
    r"isn't|aren't|wasn't|weren't|wouldn't|shouldn't|couldn't|haven't|hasn't|hadn't|mustn't|"
    r'refuse|refuses|refused|reject|rejects|rejected|decline|declines|declined|cancel|canceled|cancelled|'
    r'exclude|excluded|excluding)\b',
    caseSensitive: false);
final RegExp _plainNegation = RegExp(r"^(?:no|not|never|cannot|\w+n't)$");
/// The character at [i] of [s] is a negation: 别 not in 分别, 特别, 区别 and the like, nor across punctuation.
bool _zhNot(String s, int i) => '不没未'.contains(s[i]) || (s[i] == '别' && (i == 0 || !'分特区个告差级类性识辨'.contains(s[i - 1])));
final RegExp _zhNegation = RegExp(r'不能|不可以|不行|不要|不是|没有|拒绝|取消|不含|不|没|别|非|无|未|否');

/// The sentence adds a negation the voice did not say, or drops one from what is most of it
/// ("我们可以接受" after "我们不能接受").
bool _negationDiffers(String piece, String spoken, {required bool cjk}) {
  List<String> negations(String t) => [
        for (final m in (cjk ? _zhNegation : _enNegation).allMatches(cjk ? t : stripNonSpeech(t).replaceAll('’', "'")))
          m[0]!.toLowerCase(),
      ];
  final pNeg = negations(piece), sNeg = negations(spoken);
  final pool = <String, int>{};
  for (final n in sNeg) {
    pool[n] = (pool[n] ?? 0) + 1;
  }
  for (final n in pNeg) {
    final left = pool[n] ?? 0;
    if (left <= 0) return true;
    pool[n] = left - 1;
  }
  return sNeg.length > pNeg.length && _compact(piece).length * 3 >= _compact(spoken).length * 2;
}

final RegExp _zhProtected = RegExp(
    r'[\uE000-\uF8FF零〇一二两三四五六七八九十百千万亿半箱件个斤克吨米套批台包盒袋天周月年时分秒块元毛角美欧港英日含税不没别非无否东西南北左右上下前后内外进出口买卖吗呢吧]');

/// Interjections a recognizer adds or drops; never 吗, 呢 or 吧, so a question is never an echo of
/// a statement.
const Set<String> _zhParticles = {'啊', '哦', '嗯', '呀', '嘛', '哈', '噢', '啦', '呗'};

bool _question(String c) => c == '吗' || c == '呢';

/// In-order characters: the sentence is a stretch of the voice, or an alignment that covers 85%
/// of it, changes no character but a particle, and skips no protected one (东门 -> 西门 is kept).
bool _cjkEcho(String p, String s) {
  if (p.length > s.length + 4) return false;
  final pc = p.split(''), sc = s.split('');
  for (var at = s.indexOf(p); at >= 0; at = s.indexOf(p, at + 1)) {
    // A statement answering a question is kept.
    if (at + p.length >= s.length || !_question(s[at + p.length])) return true;
  }
  final m = pc.length, n = sc.length;
  final dp = List.generate(m + 1, (_) => List<int>.filled(n + 1, 0));
  for (var i = 1; i <= m; i++) {
    for (var j = 1; j <= n; j++) {
      dp[i][j] = pc[i - 1] == sc[j - 1]
          ? dp[i - 1][j - 1] + 1 : (dp[i - 1][j] >= dp[i][j - 1] ? dp[i - 1][j] : dp[i][j - 1]);
    }
  }
  if (dp[m][n] * 100 < m * 85) return false;
  final matchedP = List<bool>.filled(m, false);
  final matchedS = <int>{};
  for (var i = m, j = n; i > 0 && j > 0;) {
    if (pc[i - 1] == sc[j - 1] && dp[i][j] == dp[i - 1][j - 1] + 1) {
      matchedP[--i] = true;
      matchedS.add(--j);
    } else if (dp[i - 1][j] >= dp[i][j - 1]) {
      i--;
    } else {
      j--;
    }
  }
  for (var k = 0; k < m; k++) {
    if (!matchedP[k] && !_zhParticles.contains(pc[k])) return false;
  }
  if (matchedS.isEmpty) return false;
  final first = matchedS.reduce((a, b) => a < b ? a : b), last = matchedS.reduce((a, b) => a > b ? a : b);
  if (last + 1 < n && _question(sc[last + 1])) return false;
  if (last - first + 1 > m + 3) return false;
  var skipped = 0;
  for (var k = first; k <= last; k++) {
    if (matchedS.contains(k)) continue;
    if (_zhProtected.hasMatch(sc[k])) return false;
    if (!_zhParticles.contains(sc[k])) skipped++;
  }
  return skipped <= 2;
}

/// Words that carry no content, which a recognizer adds or drops.
const Set<String> _enFillers = {'a', 'an', 'the', 'and', 'so', 'oh', 'uh', 'um', 'well', 'please'};

/// Words never skipped or respelled: ordinals, units, money, time, polarity, direction, trade.
const Set<String> _enProtected = {
  'first', 'second', 'third', 'fourth', 'fifth', 'sixth', 'seventh', 'eighth', 'ninth', 'tenth',
  'eleventh', 'twelfth', 'thirteenth', 'fourteenth', 'fifteenth', 'sixteenth', 'seventeenth',
  'eighteenth', 'nineteenth', 'twentieth', 'thirtieth',
  'box', 'boxes', 'piece', 'pieces', 'unit', 'units', 'item', 'items', 'set', 'sets', 'pack', 'packs',
  'bag', 'bags', 'case', 'cases', 'carton', 'cartons', 'pallet', 'pallets', 'crate', 'crates',
  'kg', 'kgs', 'kilogram', 'kilograms', 'g', 'gram', 'grams', 'jin', 'catty', 'catties', 'lb', 'lbs', 'ton', 'tons',
  'm', 'meter', 'meters', 'cm', 'mm', 'km', 'inch', 'inches', 'foot', 'feet',
  'yuan', 'rmb', 'cny', 'usd', 'dollar', 'dollars', 'eur', 'euro', 'euros', 'hkd', 'gbp', 'pound', 'pounds',
  'day', 'days', 'week', 'weeks', 'month', 'months', 'year', 'years', 'hour', 'hours', 'minute', 'minutes',
  'today', 'tomorrow', 'yesterday', 'morning', 'afternoon', 'evening', 'night', 'am', 'pm',
  'monday', 'tuesday', 'wednesday', 'thursday', 'friday', 'saturday', 'sunday',
  'january', 'february', 'march', 'april', 'may', 'june',
  'july', 'august', 'september', 'october', 'november', 'december',
  'yes', 'no', 'not', 'never', 'can', 'cannot', "can't", 'will', "won't", 'do', "don't", 'does', "doesn't",
  'did', "didn't", 'accept', 'refuse', 'reject', 'decline', 'agree', 'disagree', 'include', 'included',
  'exclude', 'excluded', 'before', 'after', 'left', 'right', 'east', 'west', 'north', 'south',
  'northeast', 'northwest', 'southeast', 'southwest', 'front', 'back', 'top', 'bottom', 'inside', 'outside',
  'enter', 'exit', 'buy', 'sell', 'add', 'remove', 'more', 'less', 'higher', 'lower', 'up', 'down',
  'in', 'out', 'with', 'without', 'tax', 'net', 'gross', 'deposit', 'balance', 'or',
};

/// In-order words (exact 4 points, a respelling 3): at least 80% of the sentence (85% over 8
/// words) aligned, no unaligned word but a filler, and at most one content word of the voice
/// skipped inside the stretch ("Alex called Sam" after "Sam called Alex" is kept).
bool _englishEcho(List<String> pw, List<String> sw) {
  final m = pw.length, n = sw.length;
  if (m == 0 || n == 0 || m > n + 2) return false;
  int bonus(String a, String b) => a == b ? 4 : (_wordsAlike(a, b) ? 3 : 0);
  final score = List.generate(m + 1, (_) => List<int>.filled(n + 1, 0));
  final count = List.generate(m + 1, (_) => List<int>.filled(n + 1, 0));
  for (var i = 1; i <= m; i++) {
    for (var j = 1; j <= n; j++) {
      var (best, cnt) = score[i][j - 1] > score[i - 1][j]
          ? (score[i][j - 1], count[i][j - 1]) : (score[i - 1][j], count[i - 1][j]);
      final b = bonus(pw[i - 1], sw[j - 1]);
      if (b > 0) {
        final (ds, dc) = (score[i - 1][j - 1] + b, count[i - 1][j - 1] + 1);
        if (ds > best || (ds == best && dc > cnt)) (best, cnt) = (ds, dc);
      }
      score[i][j] = best;
      count[i][j] = cnt;
    }
  }
  if (count[m][n] / m < (m <= 8 ? 0.80 : 0.85)) return false;
  final matchedP = List<bool>.filled(m, false);
  final matchedS = <int>{};
  for (var i = m, j = n; i > 0 && j > 0;) {
    final b = bonus(pw[i - 1], sw[j - 1]);
    if (b > 0 && score[i][j] == score[i - 1][j - 1] + b && count[i][j] == count[i - 1][j - 1] + 1) {
      matchedP[--i] = true;
      matchedS.add(--j);
    } else if (score[i - 1][j] >= score[i][j - 1]) {
      i--;
    } else {
      j--;
    }
  }
  for (var k = 0; k < m; k++) {
    if (!matchedP[k] && (_enProtected.contains(pw[k]) || !_enFillers.contains(pw[k]))) return false;
  }
  if (matchedS.isEmpty) return false;
  final first = matchedS.reduce((a, b) => a < b ? a : b), last = matchedS.reduce((a, b) => a > b ? a : b);
  if (last - first + 1 > m + 3) return false;
  var skipped = 0;
  for (var k = first; k <= last; k++) {
    if (matchedS.contains(k)) continue;
    if (_enProtected.contains(sw[k]) || _isMark(sw[k])) return false;
    if (!_enFillers.contains(sw[k])) skipped++;
  }
  return skipped <= 1;
}

/// Pairs where a doubled letter changes the word ("later"/"latter"); never respellings.
const Set<String> _doubledPairs = {
  'feel', 'fell', 'meet', 'met', 'later', 'latter', 'diner', 'dinner', 'desert', 'dessert',
  'holy', 'holly', 'super', 'supper', 'coma', 'comma', 'hoping', 'hopping', 'striped',
  'stripped', 'taping', 'tapping', 'robing', 'robbing', 'moping', 'mopping', 'fury', 'furry',
  'baring', 'barring', 'staring', 'starring', 'scaring', 'scarring', 'spiting', 'spitting',
  'biter', 'bitter', 'cuter', 'cutter', 'filed', 'filled', 'piled', 'pilled', 'tiled', 'tilled',
  'mated', 'matted', 'hated', 'hatted', 'rated', 'ratted', 'caned', 'canned', 'pined', 'pinned',
  'tined', 'tinned', 'planed', 'planned',
};

final RegExp _doubled = RegExp(r'([a-z])\1+');

/// A recognizer's respelling of the same word ("Yezi"/"Yeezy", "colour"/"color"), never two
/// words ("Boston"/"Bolton", "John"/"Joan", "send"/"sent").
bool _wordsAlike(String a, String b) {
  if (a == b) return true;
  if (_enProtected.contains(a) || _enProtected.contains(b) || _doubledPairs.contains(a) || _doubledPairs.contains(b)) {
    return false;
  }
  return a.length >= 4 && b.length >= 4 && a[0] == b[0] && _spellingKey(a) == _spellingKey(b);
}

String _spellingKey(String w) {
  var s = w;
  for (final (from, to, min) in const [('our', 'or', 5), ('ise', 'ize', 6), ('tre', 'ter', 6)]) {
    if (s.length >= min && s.endsWith(from)) {
      s = '${s.substring(0, s.length - 3)}$to';
      break;
    }
  }
  s = s.replaceAllMapped(_doubled, (m) => m[1]!);
  if (s.length >= 4) {
    if (s.endsWith('ey') || s.endsWith('ie')) {
      s = '${s.substring(0, s.length - 2)}i';
    } else if (s.endsWith('y') && !'aeiou'.contains(s[s.length - 2])) {
      s = '${s.substring(0, s.length - 1)}i';
    }
  }
  return s;
}
