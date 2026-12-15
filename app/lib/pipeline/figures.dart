/// README section 5, step 1. Read English, Mandarin and mixed figures in v1's canonical forms.
/// Each figure owns its limit (at least, 最多) and negation (not 15, 不要).
library;

/// One figure of a text, at [start]..[end].
class Figure {
  Figure(this.kind, this.value, this.start, this.end,
      {this.unit, this.raw, this.soft = false, this.counted = false, this.kuai = false, this.alts = const {}});

  /// Times use minutes, dates use month * 100 + day and codes preserve individual digits.
  final String kind;
  final num value;
  final int start, end;
  /// [unit]: the currency (`$`: a dollar of no named country) or unit. [raw]: a code's digits, an ambiguous form.
  final String? unit, raw;
  /// Articles are soft, nouns signal counts, and bare 块 can be a classifier (20块玻璃).
  final bool soft, counted, kuai;
  /// Other readings: an ordinal's number, an ambiguous form's, `split:a:b` for its parts said apart ("seven eleven").
  final Set<String> alts;
  String cmp = '';
  bool negated = false;

  /// A bare hour (十一点: 11:00, 23:00 or eleven points) or an ambiguous form.
  bool get ambiguous => kind == 'ambiguous' || (kind == 'time' && alts.isNotEmpty);
  String get _p => '$cmp${negated ? '!' : ''}';
  String get key => _p +
      switch (kind) {
        'money' => '${_money(unit)}:${_fmt(value)}',
        'measure' => '${_units[unit]!.$1}:${_fmt(value * _units[unit]!.$2)}',
        'code' when raw!.startsWith('0') => 'code:$raw',
        'number' || 'code' => 'n:${_fmt(value)}',
        _ => '$kind:${kind == 'ambiguous' ? raw : _fmt(value)}',
      };
  Set<String> get keys => {key, for (final a in alts) '$_p$a'};

  String get canonical => cmp +
      switch (kind) {
        'money' || 'measure' => '${_fmt(value)} ${kind == 'money' ? _money(unit) : unit}',
        'percent' => '${_fmt(value)}%',
        'time' => '${value ~/ 60}:${'${value % 60}'.padLeft(2, '0')}',
        'date' => '${value ~/ 100}/${value % 100}',
        'month' => 'M${_fmt(value)}', 'weekday' => 'WD${_fmt(value)}', 'quarter' => 'Q${_fmt(value)}',
        'ordinal' =>
            '${_fmt(value)}${const {1: 'st', 2: 'nd', 3: 'rd'}[value % 100 ~/ 10 == 1 ? 0 : value % 10] ?? 'th'}',
        'code' || 'ambiguous' => '$raw${kind == 'code' ? '' : '?'}',
        _ => _fmt(value),
      };
}

class FigureCheck {
  FigureCheck(this.heard, this.translated, this.missing, this.extra, {required this.rolesNeeded});
  final List<String> heard, translated, missing, extra;

  /// Two figures of one kind on a side, or one with two readings: step 2's work.
  final bool rolesNeeded;
  bool get differ => missing.isNotEmpty || extra.isNotEmpty;

  Map<String, Object?> toJson() => {'verdict': differ ? 'differ' : 'same', 'heard': heard, 'translated': translated,
        if (missing.isNotEmpty) 'missing': missing, if (extra.isNotEmpty) 'extra': extra, 'roles_needed': rolesNeeded};
}

bool hasFigures(String text) => readFigures(text).any((f) => !f.soft);

FigureCheck checkFigures(String heard, String translation) {
  final a = readFigures(heard), b = readFigures(translation), ra = [...a], rb = [...b];
  void pass(bool Function(Figure x, Figure y) ok, {bool soft = false}) {
    for (final x in [...ra]) {
      final k = rb.indexWhere((y) => (soft || (!x.soft && !y.soft)) && ok(x, y));
      if (k >= 0 && ra.remove(x)) rb.removeAt(k);
    }
  }

  pass((x, y) => x.key == y.key && x.counted == y.counted);
  pass((x, y) => x.key == y.key);
  pass((x, y) => x.key == y.key, soft: true);
  // One currency in play: a price said without it ("$200 and 300" = "200和300美元"), never a count.
  if ({for (final f in [...a, ...b]) if (f.kind == 'money') _money(f.unit)}.length == 1) {
    pass((x, y) {
      final (m, n) = x.kind == 'money' ? (x, y) : (y, x);
      return m.kind == 'money' && n.kind == 'number' && (!n.counted || m.kuai) && n.key == '${m._p}n:${_fmt(m.value)}';
    });
  }
  // Against a form with two readings, a price or a measure is also its bare number ("four fifty" = 四块五).
  Set<String> reads(Figure f, Figure o) => {...f.keys,
        if (o.ambiguous && !f.ambiguous && const {'number', 'money', 'measure'}.contains(f.kind))
          '${f._p}n:${_fmt(f.value)}'};
  pass((x, y) => reads(x, y).intersection(reads(y, x)).isNotEmpty);
  // A form said back to back pairs with its two parts said apart ("seven eleven" = "7-11").
  for (final (side, other) in [(ra, rb), (rb, ra)]) {
    for (final f in [...side]) {
      final parts = f.alts.firstWhere((a) => a.startsWith('split:'), orElse: () => '').split(':');
      if (parts.length < 3) continue;
      final i = other.indexWhere((d) => !d.soft && d.key == '${f._p}n:${parts[1]}');
      final j = other.indexWhere((d) => !d.soft && d.key == 'n:${parts[2]}');
      if (i < 0 || j < 0 || i == j) continue;
      side.remove(f);
      other..removeAt(i > j ? i : j)..removeAt(i > j ? j : i);
    }
  }
  // A packed dance count can match only consecutive, unqualified beats in their spoken order.
  final signed = RegExp(r'[+＋−－-]\s*$');
  bool bare(Figure f, String text) => !f.counted && f._p.isEmpty && f.value is int && f.value > 0 &&
      (!f.soft || f.value == 1) && !signed.hasMatch(text.substring(0, f.start));
  final count = RegExp(r'^[1-9]{3,8}$');
  for (final (side, other, src, dst) in [(ra, rb, heard, translation), (rb, ra, translation, heard)]) {
    for (final f in [...side]) {
      if ((f.kind != 'number' && f.kind != 'code') || !bare(f, src) || !count.hasMatch(f.canonical)) continue;
      final digits = f.canonical;
      for (var i = 0; i + digits.length <= other.length; i++) {
        final run = other.getRange(i, i + digits.length);
        if (!run.every((d) => d.kind == 'number' && d.value <= 9 && bare(d, dst))) continue;
        if (run.map((d) => d.value).join() != digits) continue;
        side.remove(f);
        other.removeRange(i, i + digits.length);
        break;
      }
    }
  }
  String show(Figure f) => f.negated ? '${f.canonical} (negated)' : f.canonical;
  List<String> list(List<Figure> fs, String Function(Figure) f) => [for (final x in fs) if (!x.soft) f(x)];
  return FigureCheck(list(a, (f) => f.canonical), list(b, (f) => f.canonical), list(ra, show), list(rb, show),
      rolesNeeded: _rolesNeeded(a) || _rolesNeeded(b));
}

bool _rolesNeeded(List<Figure> fs) {
  final h = [for (final f in fs) if (!f.soft) f];
  String group(Figure f) => switch (f.kind) {
        'number' || 'ordinal' || 'code' => 'n', 'money' => _money(f.unit),
        'measure' => _units[f.unit]!.$1, _ => f.kind };
  bool pair(Figure p, Figure q) => group(p) == group(q) || (p.kind == 'money' && q.kind == 'number' && !q.counted);
  return h.any((f) => f.ambiguous) ||
      [for (var x = 0; x < h.length; x++) for (final q in h.skip(x + 1)) pair(h[x], q) || pair(q, h[x])].contains(true);
}

String _money(String? unit) => unit == r'$' ? 'USD' : unit!;
String _fmt(num v) =>
    v == v.roundToDouble() ? '${v.round()}' : v.toStringAsFixed(4).replaceFirst(RegExp(r'\.?0+$'), '');

const _zhUnits = {'十': 10, '百': 100, '千': 1000, '万': 10000, '亿': 100000000};
const _clsChars = '个台件箱只包张位次条份套辆架棵颗批种轮把根支瓶盒袋罐桶卷双对副笔单款样类项节场趟遍回句步堆群排组碗盘杯壶串束名人片封页本册部篇柜托年周';
const _cls = '[$_clsChars](?![邮装括含运管付币])';

/// What may follow a 块 that is a price, not the piece classifier ("20块钱", "20块吧").
const _priceFollowers = '钱零〇一二两三四五六七八九十百千万亿半每多左的了吧呢啊吗呀嘛哦啦呗就都也还而和或跟与到至给买卖付是不没起以整人美港欧日韩澳加新英够能可算内上下来这那么';
Map<String, int> _index(String words, int Function(int) value) =>
    {for (final (i, w) in words.split(' ').indexed) w: value(i)};
final _enSmall = _index('zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen '
    'fifteen sixteen seventeen eighteen nineteen', (i) => i);
final _enTens = _index('twenty thirty forty fifty sixty seventy eighty ninety', (i) => (i + 2) * 10);
const _enScale = {'hundred': 100, 'thousand': 1000, 'million': 1000000, 'billion': 1000000000};
final _enOrdinal = {'firstly': 1, 'secondly': 2, 'thirdly': 3, ..._index('first second third fourth fifth sixth '
    'seventh eighth ninth tenth eleventh twelfth thirteenth fourteenth fifteenth sixteenth seventeenth eighteenth '
    'nineteenth twentieth', (i) => i + 1)};
final _months = 'january february march april may june july august september october november december'.split(' ');
final _weekdays = 'monday tuesday wednesday thursday friday saturday sunday'.split(' ');

/// Words with a numeral in them that are not figures: names, 唯一 (only), 十分 (very).
final _notFigures = RegExp(r'四川|三星|三亚|三峡|三国|九江|十堰|五粮液|八宝粥|唯一|统一|单一|逐一|(?<![点\d零〇一二两三四五六七八九十])十分(?![钟之钱])');
final _arabic = RegExp(r'\d{1,3}(?:,\d{3})+(?!\d)(?:\.\d+)?|\d+(?:\.\d+)?');
final _word = RegExp(r"[a-z]+(?:'[a-z]+)?");
final _gap = RegExp(r'[ \-]*,?[ \-]*');
final _list = RegExp(r'[0-9零〇一二两三四五六七八九](?:\s*[、，,]\s*[0-9零〇一二三四五六七八九]'
    r'(?![0-9.]|\s*(?:hundred|thousand|million|billion|point|[十百千万亿点]))){2,}');
final _scale = RegExp(r'\s?(hundred|thousand|million|billion|mil|mln|bn|grand|dozen|k|m|b)(?![a-z])');
final _minus = RegExp(r'(?:(?<![a-z0-9.])-|(?<![a-z])minus\s+|负)$');
final _noun = RegExp(r'\s+(?:boxes|pieces|pcs|units|items|cartons|cases|crates|pallets|containers|sets|bags|bottles'
    r'|packs|packets|packages|rolls|bundles)(?![a-z])');
final _period = RegExp(r'(上午|早上|清晨|凌晨|半夜|中午|下午|傍晚|晚上|夜间|晚间|夜里)\s*$');
final _zhKeyword = RegExp(r'(半价)|(百分之?百)|(一半)|(?<![零〇一二两三四五六七八九十\d])(?:周|星期|礼拜)([一二三四五六日天1-7])|半个?');
final _kuaiTail = RegExp('(半)|零([一二三四五六七八九]|\\d)分|([一二两三四五六七八九]|\\d)[毛角]?(?:([一二三四五六七八九]|\\d)分?)?'
    '(?!$_cls|[打斤公克吨米天块元钱])');
final _mayCue = RegExp(r'(?<![a-z])(?:in|of|since|until|till|by|from|early|late|mid'
    r'|next|last|this|before|after|during)\s+$');
const _ranges = {'一两', '两三', '三四', '四五', '五六', '六七', '七八', '八九', '三五'};
/// The figure reader's units (each with its group and its size in the group's base) and currencies, as written.
const Map<String, (String, num)> _units = {
  'g': ('mass', 1), 'jin': ('mass', 500), 'kg': ('mass', 1000), 'ton': ('mass', 1000000), 'mm': ('len', .001), //
  'cm': ('len', .01), 'm': ('len', 1), 'km': ('len', 1000), 'min': ('time', 1), 'hr': ('time', 60), 'day': ('day', 1),
};
final _ccy = RegExp(r'\s*(?:(?<HKD>hong kong dollars?|hk\$|hkd|港币|港元)|(?<TWD>(?:new )?taiwan dollars?|nt\$|ntd|twd'
    r'|新?台币)|(?<SGD>singapore dollars?|s\$|sgd|新加坡元|新币)|(?<AUD>australian dollars?|a\$|aud|澳元|澳币)'
    r'|(?<CAD>canadian dollars?|c\$|cad|加元|加币)|(?<USD>u\.?s\.? dollars?|us\$|usd|美元|美金)|(?<EUR>euros?|eur|€|欧元)'
    r'|(?<GBP>pounds?|gbp|£|英镑)|(?<JPY>japanese yen|yen|jpy|日元)|(?<CNY>chinese yuan|yuan|rmb|cny|¥|元|人民币|块钱)'
    r'|(?<KUAI>块)|(?<D>dollars?|\$))(?![a-z])');
const _ccyCodes = 'usd|cny|rmb|eur|hkd|gbp|jpy|twd|ntd|sgd|aud|cad';
final _skip = RegExp(r'(?:' '$_ccyCodes' r')(?=\d)|[a-z0-9]+'); // B2B, A4: no figure
final _ccyBefore = RegExp(r'(?:(?<![a-z])(?:us|hk|nt|s|a|c)?\$|¥|€|£|(?<![a-z])(?:' '$_ccyCodes' r'))\s?$');
final _unit = RegExp(r'\s*(?:(?<kg>kilograms?|kilos?|kgs?|千克|公斤)|(?<g>grams?|g|克)|(?<ton>tonnes?|tons?|吨)'
    r'|(?<jin>jin|catty|catties|斤)|(?<mm>millimet(?:er|re)s?|mm|毫米)|(?<cm>centimet(?:er|re)s?|cm|厘米)'
    r'|(?<km>kilomet(?:er|re)s?|km|公里|千米)|(?<m>met(?:er|re)s?|m|米)|(?<min>minutes?|mins?|分钟)'
    r'|(?<hr>hours?|hrs?|个?(?:小时|钟头))|(?<day>days?|天))(?![a-z])');

String _named(Match m) => (m as RegExpMatch).groupNames.firstWhere((n) => m.namedGroup(n) != null);
int _zd(String c) => c == '〇' ? 0 : (c == '两' ? 2 : '零一二三四五六七八九'.indexOf(c));
bool _digit(String c) => c.isNotEmpty && c.codeUnitAt(0) ^ 0x30 < 10;
int _dv(String c) => _digit(c) ? c.codeUnitAt(0) - 48 : _zd(c);
bool _letter(String lo, int i) => i >= 0 && i < lo.length && lo.codeUnitAt(i) >= 97 && lo.codeUnitAt(i) <= 122;
bool _han(String c) => c.isNotEmpty && c.codeUnitAt(0) >= 0x4E00 && c.codeUnitAt(0) <= 0x9FFF;
String _at(String t, int i) => i < t.length ? t[i] : '';
num _product(String units) => units.split('').fold<num>(1, (p, c) => p * _zhUnits[c]!);

/// Keep original positions. An unreadable text yields no figures.
List<Figure> readFigures(String text) {
  // Full-width forms become ASCII; a full-width comma stays Chinese unless it groups digits (１，０００).
  bool fw(int k) => k >= 0 && k < text.length && text.codeUnitAt(k) >= 0xFF10 && text.codeUnitAt(k) <= 0xFF19;
  final t = String.fromCharCodes([
    for (final (i, c) in text.codeUnits.indexed)
      c >= 0xFF01 && c <= 0xFF5E && (c != 0xFF0C || (fw(i - 1) && fw(i + 1))) ? c - 0xFEE0 : c
  ]).replaceAllMapped(_notFigures, (m) => ' ' * m[0]!.length);
  final lo = String.fromCharCodes(t.codeUnits.map((c) => c >= 65 && c <= 90 ? c + 32 : (c == 0x2019 ? 39 : c)));
  final out = <Figure>[];
  try {
    for (var i = 0; i < t.length;) {
      final fs = _letter(lo, i) ? (_letter(lo, i - 1) ? const <Figure>[] : _english(t, lo, i)) : _chinese(t, lo, i);
      out.addAll(fs);
      i = fs.isNotEmpty ? fs.last.end : (_skip.matchAsPrefix(lo, i)?.end ?? i + 1); // RMB500's digits are read
    }
    // A limit governs one figure in its clause. Check negation before the limit or the figure.
    for (var k = 0; k < out.length; k++) {
      final f = out[k], from = k == 0 ? 0 : out[k - 1].end;
      var before = lo.substring(from, f.start < from ? from : f.start);
      final cut = before.lastIndexOf(RegExp(r'[,，。！？.!?;；\n]'));
      before = before.substring(cut + 1);
      final m = _enCmp.firstMatch(before), lead = m == null ? '' : before.substring(0, m.start);
      // "went up to 50" and "from 15 up to 50" are no limits.
      final range = m?[2] == 'up to' && (_motion.hasMatch(lead) || (k > 0 && cut < 0 && lead.trim().isEmpty));
      var scope = before;
      if (m != null && !range) {
        final c = _cmpOf(m[2]!);
        f.cmp = m[1] == null ? c : const {'>': '<=', '<': '>=', '>=': '<', '<=': '>'}[c]!;
        scope = lead;
      } else if (_limitWord.allMatches(before).lastOrNull case final l?) {
        f.cmp = _cmpOf(l[0]!);
        scope = before.substring(0, l.start);
      } else if (_cmpAfter.matchAsPrefix(lo, f.end) case final a?) {
        f.cmp = _cmpOf((a[1] ?? a[2] ?? a[3])!);
      }
      f.negated = _enNegation.hasMatch(scope) || _zhNegated(scope);
    }
  } catch (_) {
    return const [];
  }
  return out;
}

List<Figure> _chinese(String t, String lo, int i) {
  final k = _zhKeyword.matchAsPrefix(t, i);
  if (k?[1] != null || k?[2] != null) return [Figure('percent', k![1] != null ? 50 : 100, i, k.end)];
  if (k?[3] != null) return [Figure('percent', 50, i, k!.end, soft: true)];
  if (k?[4] case final d?) {
    final n = '一二三四五六日天1234567'.indexOf(d);
    return [Figure('weekday', n < 6 ? n + 1 : (n < 8 ? 7 : n - 7), i, k!.end)];
  }
  final u = k == null ? null : _unit.matchAsPrefix(lo, k.end); // 半斤, 半个小时; 半天 is "a long while"
  if (u != null) return [Figure('measure', .5, i, u.end, unit: _named(u), soft: _named(u) == 'day')];
  return _digit(t[i]) || _zd(t[i]) >= 0 || t[i] == '十' ? _number(t, lo, i) : const [];
}

List<Figure> _english(String t, String lo, int i) {
  final w = _word.matchAsPrefix(lo, i)![0]!, e = i + w.length, before = lo.substring(0, i);
  final q3 = RegExp(r'q([1-4])(?![a-z0-9])').matchAsPrefix(lo, i);
  if (q3 != null) return [Figure('quarter', int.parse(q3[1]!), i, q3.end)];
  if (_weekdays.contains(w)) return [Figure('weekday', _weekdays.indexOf(w) + 1, i, e)];
  final mo = _months.indexOf(w) + 1;
  if (mo > 0) {
    // "May 5", "May the 5th", "May first"; "may" alone is the month only after "in", "by", "early" and the like.
    final d = RegExp(r'\s+(?:the\s+)?(?:(\d{1,2})(?:st|nd|rd|th)?(?![\d:a-z])|([a-z]+))').matchAsPrefix(lo, e);
    final day = d?[1] != null ? int.parse(d![1]!) : _enOrdinal[d?[2]];
    if (day != null) return [Figure('date', mo * 100 + day, i, d!.end)];
    return w != 'may' || _mayCue.hasMatch(before) ? [Figure('month', mo, i, e)] : const [];
  }
  final o = _enOrdinal[w];
  if (o != null) {
    // "a second" is a moment, "a third" a fraction.
    final article = RegExp(r'(?:^|[^a-z0-9])(?:a|an|one|per|every|each|this|any|split|\d+)\s+$').hasMatch(before);
    if (article && (w == 'second' || o > 2)) return const [];
    final q = RegExp(r'\s+(quarter)(?![a-z])|\s+of\s+([a-z]+)').matchAsPrefix(lo, e);
    if (q?[1] != null && o <= 4) return [Figure('quarter', o, i, q!.end)];
    final m = q?[2] == null ? 0 : _months.indexOf(q![2]!) + 1;
    if (m > 0) return [Figure('date', m * 100 + o, i, q!.end)];
    return [Figure('ordinal', o, i, e, soft: o == 1 || w.endsWith('ly'), alts: {'n:$o'})];
  }
  if (w == 'both') return [Figure('number', 2, i, e, soft: true)];
  if (w == 'half') {
    final h = RegExp(r'[\s-]+(?:(a dozen)|(price)|an?\s+)').matchAsPrefix(lo, e);
    final u = h == null ? null : _unit.matchAsPrefix(lo, h.end);
    if (h?[1] != null) return [Figure('number', 6, i, h!.end, soft: true)];
    if (h?[2] != null) return [Figure('percent', 50, i, h!.end)];
    if (u != null) return [Figure('measure', .5, i, u.end, unit: _named(u))];
    return [Figure('percent', 50, i, e, soft: true)];
  }
  return _number(t, lo, i);
}

/// Chinese numerals and digits at [i] give (value, end, a unit read). 三百五 = 350, 三百五一个 = 350 + 1.
(num, int, bool)? _zhInt(String t, int i) {
  num yi = 0, wan = 0, sec = 0;
  num? dig;
  var last = 0, zero = false, j = i;
  for (; j < t.length; j++) {
    final c = t[j], u = _zhUnits[c] ?? 0, d = _zd(c), a = _arabic.matchAsPrefix(t, j), next = _at(t, j + 1);
    if (a != null || d > 0 || (d == 0 && j == i)) {
      if (dig != null || (last > 0 && c == '两' && !_zhUnits.containsKey(next))) break;
      if (last >= 100 && !zero && c == '一' && next.isNotEmpty && '$_clsChars打斤公吨米克天小分'.contains(next)) break;
      dig = a != null ? num.parse(a[0]!.replaceAll(',', '')) : d;
      j = (a?.end ?? j + 1) - 1;
    } else if (d == 0) {
      zero = true;
    } else if (u > 0 && u < 10000 && (dig != null || u == 10)) {
      (sec, dig, last, zero) = (sec + (dig ?? 1) * u, null, u, false);
    } else if (u == 10000 && sec + (dig ?? 0) > 0) {
      (wan, sec, dig, last, zero) = ((sec + (dig ?? 0)) * u, 0, null, u, false);
    } else if (u > 10000 && yi + wan + sec + (dig ?? 0) > 0) {
      (yi, wan, sec, dig, last, zero) = ((yi + wan + sec + (dig ?? 0)) * u, 0, 0, null, u, false);
    } else {
      break;
    }
  }
  if (j == i) return null;
  if (dig != null && last >= 100 && !zero) dig = dig * last / 10;
  return (yi + wan + sec + (dig ?? 0), j, last > 0);
}

int _clock(int h, String? period, String? ampm) => switch (ampm ?? period) {
      'a' || '凌晨' || '半夜' => h == 12 ? 0 : h,
      'p' || '下午' || '傍晚' => h < 12 ? h + 12 : h,
      '中午' => h < 6 ? h + 12 : h,
      '晚上' || '夜间' || '晚间' || '夜里' => h == 12 ? 0 : (h < 12 ? h + 12 : h),
      _ => h,
    };

/// The figure (or the two ends of a range: 两三千) whose number starts at [i].
List<Figure> _number(String t, String lo, int i) {
  var s = i, e = i, one = false, zh = false, dozen = false;
  num v = 0;
  String? code;
  final out = <Figure>[];
  List<Figure> done(String kind, num value,
          {int? to, String? unit, bool counted = false, bool kuai = false, Set<String> alts = const {}}) =>
      [...out, Figure(kind, value, s, to ?? e, unit: unit, raw: code, counted: counted || dozen, kuai: kuai, alts: alts,
          soft: one && value == 1 && (kind == 'number' || (zh && kind == 'measure')))];

  if (_letter(lo, i)) {
    // Number words at [i]: digits one by one ("three zero five"), "one fifty", "point five", "and a half", "dozen".
    final w = <({String s, int end, bool comma, bool hyphen})>[];
    for (var j = i, comma = false; w.length < 24;) {
      final m = _word.matchAsPrefix(lo, j);
      if (m == null) break;
      final g = _gap.matchAsPrefix(lo, m.end)!;
      w.add((s: m[0]!, end: m.end, comma: comma, hyphen: _at(lo, m.end) == '-'));
      (j, comma) = (g.end, g[0]!.contains(','));
      if (j == m.end) break;
    }
    int dig(int k) => k < w.length ? (_enSmall[w[k].s] ?? 10) : 10;
    (num, int, int)? card(int k) {
      num total = 0, cur = 0;
      var last = 0, n = k; // last: 1 a digit or teen, 2 a ten, 3 hundred, 4 thousand and up
      words:
      for (; n < w.length && (n == k || !w[n].comma); n++) {
        final x = w[n].s, small = _enSmall[x], tens = _enTens[x], big = _enScale[x];
        final next = n + 1 < w.length && !w[n + 1].comma ? w[n + 1].s : '';
        switch (x) {
          case _ when small != null && last != 1 && (last != 2 || (small > 0 && small < 10)):
            (cur, last) = (cur + small, 1);
          case _ when tens != null && last != 1 && last != 2: (cur, last) = (cur + tens, 2);
          case 'hundred' when cur > 0 && cur < 100 && last < 3: (cur, last) = (cur * 100, 3);
          case _ when big != null && big > 100 && last > 0: (total, cur, last) = (total + cur * big, 0, 4);
          case 'a' when n == k && (_enScale.containsKey(next) || next == 'dozen'): (cur, last) = (1, 1);
          case 'and' when last >= 3 && (_enSmall[next] ?? _enTens[next]) != null: continue;
          default: break words;
        }
      }
      return n == k ? null : (total + cur, n, last);
    }

    final c0 = card(0);
    if (c0 == null) return const [];
    var (n, last) = (c0.$2, c0.$3);
    v = c0.$1;
    var alts = const <String>{};
    if (n == 1 && dig(0) < 10) {
      // Digits one by one; the last before a scale word (or before "point" in a list with commas) starts a number.
      var k = 1;
      for (; dig(k) < 10; k++) {}
      final commas = w.take(k).skip(1).any((x) => x.comma);
      if (k < w.length && !w[k].comma && (_enScale.containsKey(w[k].s) || (commas && w[k].s == 'point'))) k--;
      if (k >= 3 || (k == 2 && !commas)) (code, n) = ([for (var x = 0; x < k; x++) dig(x)].join(), k);
    }
    if (code == null && n < w.length && !w[n].comma && last <= 2 && v >= 1 && v <= 99) {
      // Two numbers back to back: "one fifty" is 150, 1.50, 1:50 or 13:50, or 1 and 50 said apart.
      final c1 = card(n);
      if (c1 != null && c1.$1 >= 10 && c1.$1 <= 99 && c1.$3 <= 2 && !w[c1.$2 - 1].hyphen) {
        final (a, b) = (v.toInt(), c1.$1.toInt());
        alts = {
          'n:${a * 100 + b}', 'n:${_fmt(a + b / 100)}', 'split:$a:$b', //
          if (a <= 24 && b < 60) for (final h in [a, if (a > 0 && a < 12) a + 12, if (a == 12) 0]) 'time:${h * 60 + b}',
        };
        n = c1.$2;
      }
    }
    if (code != null) v = num.parse(code);
    if (alts.isEmpty && n + 1 < w.length && w[n].s == 'point' && !w[n].comma && dig(n + 1) < 10) {
      var k = n + 1;
      for (; dig(k) < 10 && (k == n + 1 || !w[k].comma); k++) {}
      (v, code, n) = (num.parse('${code ?? _fmt(v)}.${[for (var x = n + 1; x < k; x++) dig(x)].join()}'), null, k);
    }
    if (n + 2 < w.length && w[n].s == 'and' && w[n + 1].s == 'a' && w[n + 2].s == 'half') (v, n) = (v + .5, n + 3);
    dozen = n < w.length && w[n].s == 'dozen';
    if (dozen) (v, n) = (v * 12, n + 1);
    (e, one) = (w[n - 1].end, n == 1 && w[0].s == 'one');
    if (alts.isNotEmpty) {
      code = lo.substring(i, e).replaceAll('-', ' ');
      return done('ambiguous', 0, alts: alts);
    }
  } else {
    var k = i;
    for (; k < t.length && _zd(t[k]) >= 0; k++) {}
    final next = _at(t, k), list = _list.matchAsPrefix(lo, i);
    if (k - i == 2 && _ranges.contains(t.substring(i, k)) && _han(next) && !'号点月日'.contains(next)) {
      // 三四个 = 3 or 4; 两三千 = 2000 or 3000
      final u = RegExp('[十百千万亿]*').matchAsPrefix(t, k)!;
      out.add(Figure('number', _zd(t[i]) * _product(u[0]!), i, i + 1));
      (s, v, e) = (i + 1, _zd(t[i + 1]) * _product(u[0]!), u.end);
    } else if ((k - i >= 2 && !_zhUnits.containsKey(next)) || list != null) {
      // 一三八一二三四; digits in a list: 1, 2, 3, 4 / 一、二、三、四
      code = [for (final c in (list?[0] ?? t.substring(i, k)).split('')) if (_dv(c) >= 0) _dv(c)].join();
      e = list?.end ?? k;
    } else {
      final z = _zhInt(t, i);
      if (z == null) return const [];
      (v, e, zh, one) = (z.$1, z.$2, !_digit(t[i]) || z.$3, t[i] == '一' && z.$2 == i + 1);
    }
    if (code != null) v = num.parse(code);
  }
  final ar = _digit(t[i]) && code == null && !zh ? t.substring(i, e) : null;

  // Before the number: 第, 百分之, a currency, a minus.
  final ordinal = t.substring(0, s).endsWith('第'), percent = t.substring(0, s).endsWith('百分之');
  if (ordinal || percent) s -= ordinal ? 1 : 3;
  final cb = _ccyBefore.firstMatch(lo.substring(0, s));
  final ccy = cb == null ? null : _named(_ccy.matchAsPrefix(cb[0]!.trim())!);
  s = cb?.start ?? s;
  final mb = _minus.firstMatch(lo.substring(0, s));
  if (mb != null) (s, v) = (mb.start, -v);

  // Scale words and letters after digits: 4.85 million, $5k, 2bn; 1.5M without a currency is 1.5 million or 1.5 m.
  final sc = ar == null ? null : _scale.matchAsPrefix(lo, e);
  if (sc != null) {
    final x = sc[1]!, money = ccy != null || _ccy.matchAsPrefix(lo, sc.end) != null;
    final mult = switch (x) {
      'hundred' => 100, 'dozen' => 12, 'thousand' || 'grand' || 'k' => 1000, 'million' || 'mil' || 'mln' => 1000000,
      'billion' || 'bn' => 1000000000, 'm' when money => 1000000, 'b' when money => 1000000000, _ => 0, //
    };
    if (mult > 0) {
      (v, e, dozen) = (v * mult, sc.end, x == 'dozen');
    } else if (x == 'm' && t[sc.end - 1] == 'M') {
      code = '${mb != null ? '-' : ''}${t.substring(i, sc.start)}M';
      return done('ambiguous', 0, to: sc.end, alts: {'n:${_fmt(v * 1000000)}', 'len:${_fmt(v)}'});
    }
  }
  if (ordinal) {
    final c = RegExp('季度|$_cls').matchAsPrefix(t, e);
    return c?[0] == '季度' ? done('quarter', v, to: c!.end) : done('ordinal', v, to: c?.end, alts: {'n:${_fmt(v)}'});
  }

  // Bare 十一点 may be 11:00, 23:00 or eleven points. Digits after 点 can make a decimal (一点二亿).
  final h = v.toInt(), hour = v == h && h >= 0 && h <= 24 && code == null;
  final period = _period.firstMatch(t.substring(0, s))?[1];
  final hm = hour && ar != null ? RegExp(r':(\d\d)(?!\d)').matchAsPrefix(t, e) : null;
  final ap = RegExp(r"\s*(?:([ap])\.?m\.?(?![a-z])|o'clock)").matchAsPrefix(lo, hm?.end ?? e);
  if (hm != null || (hour && ap != null && h <= 12)) {
    return done('time', _clock(h, period, ap?[1]) * 60 + int.parse(hm?[1] ?? '0'), to: (ap ?? hm)!.end);
  }
  if (t.startsWith('点', e) && (zh || ar != null || code != null)) {
    final q = RegExp(r'点(?:(半)|([一三13])刻)').matchAsPrefix(t, e), m = _zhInt(t, e + 1);
    final mins = m == null ? '' : t.substring(e + 1, m.$2), fen = m != null && t.startsWith('分', m.$2);
    final clock = m != null && m.$1 < 60 && m.$1 == m.$1.toInt() && !RegExp('[点块元钱毛角个件箱斤克米]').hasMatch(_at(t, m.$2)) &&
        (fen || mins.contains('十') || RegExp(r'^\d\d$').hasMatch(mins));
    if (hour && (q != null || clock)) {
      final mm = q == null ? m!.$1 : (q[1] != null ? 30 : ('一1'.contains(q[2]!) ? 15 : 45));
      return done('time', _clock(h, period, null) * 60 + mm, to: q?.end ?? m!.$2 + (fen ? 1 : 0));
    }
    final d = RegExp(r'点([零〇一二三四五六七八九]+|\d+)').matchAsPrefix(t, e);
    if (d != null && v == v.truncate()) {
      final u = RegExp('[十百千万亿]*').matchAsPrefix(t, d.end)!;
      v = num.parse('${code ?? _fmt(v.abs())}.${d[1]!.split('').map(_dv).join()}') * (v < 0 ? -1 : 1) * _product(u[0]!);
      (code, e) = (null, u.end);
    } else if (hour) {
      final z = RegExp('点(钟|整)?').matchAsPrefix(t, e)!;
      if (period != null || z[1] != null) return done('time', _clock(h, period, null) * 60, to: z.end);
      if (one) return done('number', 1, to: z.end); // 一点: "a little"
      return done('time', h * 60, to: z.end, alts: {if (h > 0 && h < 12) 'time:${(h + 12) * 60}', 'n:$h'});
    }
  }
  if (percent) return done('percent', v);

  // Dates: 12月3日, 5月(份), 15号, 三季度, the 3rd (of December), 3 December.
  final whole = v == v.toInt() && v > 0, zhDate = whole && !_letter(lo, i);
  final md = zhDate && v <= 12 ? RegExp(r'月(?:(\d+|[零〇一二两三四五六七八九十]+)[日号]|份)?').matchAsPrefix(t, e) : null;
  if (md != null && md[1] == null) return done('month', v, to: md.end);
  if (md != null) return done('date', v * 100 + _zhInt(md[1]!, 0)!.$1, to: md.end);
  final hq = zhDate ? RegExp('[号日](?!元)|季度').matchAsPrefix(t, e) : null;
  if (hq != null && hq[0] != '季度') return done('ordinal', v, to: hq.end, alts: {'n:${_fmt(v)}'});
  if (hq != null && v <= 4) return done('quarter', v, to: hq.end);
  final th = ar != null && whole ? RegExp(r'(?:st|nd|rd|th)(?![a-z])').matchAsPrefix(lo, e) : null;
  final of = RegExp(r'\s+(?:of\s+)?([a-z]+)').matchAsPrefix(lo, th?.end ?? e);
  final mo = of == null || (of[1] == 'may' && t[of.end - 3] != 'M') ? 0 : _months.indexOf(of[1]!) + 1;
  if (whole && v <= 31 && mo > 0 && (th != null || ar != null || code == null)) {
    return done('date', mo * 100 + v, to: of!.end);
  }
  if (th != null) return done('ordinal', v, to: th.end, alts: {'n:${_fmt(v)}'});

  // Percentages: 15%, 7 percent, 三成五, 两成半, 八五折 (15% off).
  final pc = RegExp(r'\s*(?:%|percent(?![a-z])|pct(?![a-z]))').matchAsPrefix(lo, e);
  final cheng = zh && v <= 10
      ? RegExp('成([一二两三四五六七八九]|半)?(?![本交功品熟员分果绩长立套批箱倍千百万为了过着败语人年不])').matchAsPrefix(t, e)
      : null;
  final off = t.startsWith('折', e) && (zh || ar != null || code != null) ? (v < 10 && code == null ? v * 10 : v) : 0;
  if (pc != null || cheng != null || (off > 0 && off < 100)) {
    final tenth = cheng?[1] == null ? 0 : (cheng![1] == '半' ? 5 : _zd(cheng[1]!));
    code = null;
    return done('percent', pc != null ? v : (cheng != null ? v * 10 + tenth : 100 - off),
        to: (pc ?? cheng)?.end ?? e + 1);
  }

  // Money: $100, 4,850 yuan, 4850元人民币, 两块半, 四十八块五毛, 三块二毛五, 五毛钱; a bare 块 may be the classifier.
  final cm = _ccy.matchAsPrefix(lo, e), name = cm == null ? null : _named(cm);
  if (cm != null || ccy != null) {
    final n = name == null || name == 'D' ? ccy : name;
    var unit = switch (n) { null || 'D' => r'$', 'KUAI' => 'CNY', _ => n };
    e = cm?.end ?? e;
    final c2 = _ccy.matchAsPrefix(lo, e), n2 = c2 == null ? '' : _named(c2); // "yuan RMB", "$100 USD"
    if (n2 == unit || (unit == r'$' && !const {'', 'KUAI', 'CNY'}.contains(n2))) {
      (e, unit) = (c2!.end, n2 == 'D' ? unit : n2);
    }
    final tail = name == 'KUAI' || (cm != null && lo[cm.end - 1] == '元') ? _kuaiTail.matchAsPrefix(t, e) : null;
    int d(int g) => _dv(tail?[g] ?? '0');
    if (tail != null) (v, e) = (v + (tail[1] != null ? .5 : d(2) / 100 + d(3) / 10 + d(4) / 100), tail.end);
    final kuai = name == 'KUAI' && tail == null && ((_han(_at(t, e)) && !_priceFollowers.contains(_at(t, e))) ||
        (RegExp('每块(?!钱)').hasMatch(t) && !t.substring(0, s).endsWith('每块')));
    final dollars = unit == r'$' ? const ['TWD', 'HKD', 'SGD', 'AUD', 'CAD'] : const <String>[];
    return done('money', v, unit: unit, kuai: kuai, alts: {for (final c in dollars) '$c:${_fmt(v)}'});
  }
  final mao = zh && h == v ? RegExp('[毛角]钱?').matchAsPrefix(t, e) : null;
  if (mao != null) return done('money', v / 10, unit: 'CNY', to: mao.end);

  // Measures: 12 kg, 三个半小时, 两天半, 一米八, 1米8.
  final u = (t.startsWith('个半', e) ? _unit.matchAsPrefix(lo, e + 2) : null) ?? _unit.matchAsPrefix(lo, e);
  if (u != null) {
    final half = u.start > e || t.startsWith('半', u.end);
    e = u.end + (u.start == e && half ? 1 : 0);
    final tenth = t[u.end - 1] == '米'
        ? RegExp('([一二三四五六七八九]|\\d)(?![\\d零〇一二两三四五六七八九十]|$_cls|[打斤公克吨米天块元钱])').matchAsPrefix(t, e)
        : null;
    final x = v + (half ? .5 : 0) + (tenth == null ? 0 : _dv(tenth[1]!) / 10);
    return done('measure', x, unit: _named(u), to: tenth?.end);
  }

  // Counts: 38箱, 一箱半, 三打半 (42), twenty boxes.
  final cl = RegExp('(打|$_cls)(半)?').matchAsPrefix(t, e), noun = cl ?? _noun.matchAsPrefix(lo, e);
  if (noun != null) {
    final x = v + (cl?[2] != null ? .5 : 0);
    return done('number', cl?[1] == '打' ? x * 12 : x, counted: true, to: noun.end);
  }
  if (ar != null && ar.length > 1 && ar.startsWith('0') && !ar.contains('.')) code = ar; // 00127
  return done(code != null ? 'code' : 'number', v);
}

const _limits = {
  '>=': 'at least|minimum|moq|不少于|不低于|不小于|至少|最少|最低|起码|最小|起订|以上|or more|or above|and above',
  '<=': 'at most|up to|max|maximum|不超过|不多于|不大于|不高于|至多|最多|最高|顶多|最大|以下|以内|or less|or fewer|or below|and below',
  '>': 'more than|over|above|exceeding|超过|多于|大于|高于',
  '<': 'fewer than|less than|under|below|少于|小于|低于|不到|不足',
};
String _cmpOf(String w) => _limits.entries.firstWhere((e) => e.value.split('|').contains(w)).key;
final _enCmp = RegExp(r'(?<![a-z])(?:(no|not)\s+)?(more than|fewer than|less than|over|above|exceeding'
    r'|under|below|at least|at most|up to)\s*$');
final _limitWord = RegExp(r'(?<![a-z])(?:minimum|maximum|max|moq)(?![a-z])|不超过|不多于|不大于|不高于|不少于|不低于|不小于|超过|多于|大于|高于'
    r'|少于|小于|低于|不到|不足|至少|最少|最低|起码|至多|最多|最高|顶多|最小|最大|起订');
final _cmpAfter = RegExp(r'\s*(以上|以下|以内)|\s+(or more|or above|and above|or less|or fewer|or below|and below)(?![a-z])'
    r'|\s+(at most|at least|max|maximum|minimum)(?=\s*(?:[,.;!?，。；！？]|$))');
final _motion = RegExp(r'(?<![a-z])(?:went|go|goes|going|gone|rose|rise|rises|rising|risen'
    r'|climbed|jumped|grew|increased|raised|moved|came)\s*$');
final _enNegation = RegExp(r"(?:(?<![a-z])(?:not|never|cannot|no need to"
    r"|rather than|instead of)|n't)(?:\s+[a-z']+){0,3}\s*$");

/// 不, 没, 别, 并非 or 无需 in the last characters of [s]; not 是不是 (but 但是不是), 分别, 特别, 不过, 不同, 差不多.
bool _zhNegated(String s) {
  for (var k = s.length - 1; k >= 0 && k >= s.length - 4; k--) {
    final c = s[k], b = k > 0 ? s[k - 1] : '', a = _at(s, k + 1);
    if (c == '别' && !'分特区告识派级类性个'.contains(b.isEmpty ? '_' : b)) return true;
    if ((c == '非' && b == '并') || (c == '无' && a == '需')) return true;
    if (c != '不' && c != '没') continue;
    if (b.isNotEmpty && b == a && (k < 2 || !'但可要只于就总倒真凡'.contains(s[k - 2]))) continue;
    if ((c == '不' && '过仅但错同少久断'.contains(a.isEmpty ? '_' : a)) || b == '差') continue;
    return true;
  }
  return false;
}
