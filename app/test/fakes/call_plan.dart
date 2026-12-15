import 'dart:math' as math;

import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/translation.dart';

/// What speaks in the room: a person, a sound that is not speech, a person in a script outside
/// the pair, or the app's own voice heard back by the microphone.
enum PieceKind { person, tag, other, echo }

/// How the scripted translator treats one text. `slow` stays inside the deadline; `slowOnce` and
/// `failOnce` miss the first request only, so the one retry must save the sentence; `failAll`,
/// `never`, `late` (an answer after the stage gave up) and `breaks` may leave it untranslated.
enum MtKind { ok, slow, failOnce, slowOnce, failAll, late, never, breaks }

/// How the scripted voice treats the translation of one text. `failOnce` and `silentOnce` miss
/// the first request for each of its clauses (a silent request fails after 10 s, as the voice
/// adapters make a stalled clause fail); `failAll`, `silentAll` and `empty` leave the sentence
/// without voice; `breaks` ends the audio after its first chunk.
enum VoiceKind { ok, slowFirst, failOnce, silentOnce, failAll, silentAll, breaks, empty }

enum EchoMode { none, some, all }

/// One scripted utterance: [text] spoken from [atMs] of the call for [ms], labelled [label] by
/// the service ('' for no label).
class Planned {
  const Planned(this.atMs, this.ms, this.text, this.label, this.kind);

  final int atMs;
  final int ms;
  final String text;
  final String label;
  final PieceKind kind;
}

/// The recognizer's connection is dropped at [atMs]. The next [failConnects] tries to open one
/// fail, and with [againAfterMs] >= 0 the next connection is dropped again that long after it
/// opened. [withError] sends an error event first.
class Fault {
  const Fault(this.atMs, {this.failConnects = 0, this.againAfterMs = -1, this.withError = false});

  final int atMs;
  final int failConnects;
  final int againAfterMs;
  final bool withError;
}

/// The microphone's capture ends by itself at [atMs]: its stream closes, or gives an error and
/// stays silent ([withError]). The next [failStarts] tries to open one fail (the microphone is
/// busy), and with [againMs] >= 0 the capture that opens then ends again that long after, before
/// it has given any audio.
class MicEnd {
  const MicEnd(this.atMs, {this.withError = false, this.failStarts = 0, this.againMs = -1});

  final int atMs;
  final bool withError;
  final int failStarts;
  final int againMs;
}

/// The output's device stops at [atMs] (earbuds that drop) and no output can be opened for
/// [awayMs] (0: at once, as when the system falls back on another device). With [moved] the system
/// default becomes another device instead, and the one that was open plays on. At 0 ms the call
/// begins without its output.
class OutputFault {
  const OutputFault(this.atMs, {this.awayMs = 0, this.moved = false});

  final int atMs;
  final int awayMs;
  final bool moved;
}

const List<String> _enPerson = [
  'we', 'need', 'order', 'price', 'today', 'ship', 'send', 'check', 'meet', 'station', 'hotel', 'ticket', 'train',
  'office', 'sample', 'factory', 'invoice', 'contract', 'payment', 'deliver', 'quality', 'color', 'size', 'weight',
  'discount', 'customer', 'manager', 'meeting', 'question', 'answer', 'problem', 'product', 'market', 'store',
  'street', 'airport', 'taxi', 'dinner', 'lunch', 'coffee', 'water', 'phone', 'number', 'address', 'email', 'report',
  'design', 'model', 'machine', 'paper', 'label', 'photo', 'video', 'screen', 'battery', 'cable', 'charger', 'window',
  'table', 'chair', 'room', 'floor', 'building', 'bridge', 'river', 'garden', 'school', 'doctor', 'driver', 'friend',
  'family', 'weather', 'holiday', 'weekend', 'budget', 'schedule', 'deadline', 'bring', 'thank', 'good', 'new',
  'very', 'about', 'your', 'our', 'this', 'that', 'with', 'from', 'have', 'want', 'know', 'think', 'make', 'give',
];

/// The voices' English: no word of it is a person's, so only a scripted repeat says a voice's words.
/// One-word voices have words of their own, so none is the tail of a longer voice. No word of a
/// person is one the echo guard takes for a filler ("please", "well"), which it may drop with an echo.
const List<String> _enVoiceShort = [
  'amber', 'basalt', 'cedar', 'ember', 'fjord', 'garnet', 'harbor', 'indigo', 'jasper', 'lagoon', 'meadow', 'nectar',
  'onyx', 'pebble', 'quartz', 'ripple', 'saffron', 'tundra', 'umber', 'velvet', 'willow', 'xenon', 'yarrow', 'zephyr',
  'almond', 'birch', 'copper', 'glacier', 'heather', 'juniper',
];
const List<String> _enVoice = [
  'lichen', 'maple', 'nutmeg', 'orchid', 'quince', 'spruce', 'thistle', 'urchin', 'violet', 'walnut', 'acorn',
  'bramble', 'clover', 'daisy', 'falcon', 'heron', 'ibis', 'kestrel', 'marten', 'otter', 'plover', 'quail', 'raven',
  'swift', 'vole', 'wren', 'badger', 'cricket', 'egret', 'finch', 'gecko', 'hornet', 'dune', 'fern', 'iris', 'kelp',
  'lark', 'newt', 'pine', 'reed', 'tern', 'gull', 'moss', 'plum', 'sage', 'teal', 'wasp', 'zinc', 'opal', 'jade',
  'coral', 'pearl', 'slate', 'flint', 'chalk', 'brine', 'frost', 'mist', 'gale',
];
const String _zhPerson = '我们你他她这那里来去看听说话写字读书学习工作公司客户朋友老师医生司机经理电脑手网络问题答案产品市场商店街道酒火车地铁飞咖啡面条水果蔬菜衣服鞋子'
    '颜色重量质价格合同发票付款送货样设计模型器窗户桌椅房间层花学校家人假期预算划';
const String _zhVoiceShort = '春夏秋冬风雨雪云山河湖海林树草叶';
const String _zhVoice = '光影星辰晨夜梦想歌舞琴棋诗画茶香甜苦辣红蓝绿紫黑白金银铜石玉珠宝龙凤虎鹿马牛羊鱼鸟蝶蜂松竹梅兰菊莲桃李杏梨桥路亭楼阁塔城镇村庄田泉溪岸岛峰谷洞崖';

const List<(String, String)> _otherScripts = [
  ('안녕하세요 반갑습니다', 'ko'),
  ('감사합니다 내일 봐요', 'ko'),
  ('Привет, как дела?', 'ru'),
  ('Спасибо, до завтра.', 'ru'),
  ('สวัสดีครับ ยินดีที่ได้รู้จัก', 'th'),
  ('ขอบคุณมากครับ', 'th'),
  ('مرحبا كيف حالك', 'ar'),
  ('こんにちは、はじめまして', 'ja'),
  ('ありがとうございます', 'ja'),
  ('Γεια σου, τι κάνεις;', 'el'),
  ('Xin chào, rất vui được gặp bạn', 'vi'),
  ('Dziękuję bardzo, do jutra', 'pl'),
];
const List<String> _tags = ['[laughter]', '(music)', '*cough*', '♪♪♪', '[noise]', '（笑）'];

final RegExp _han = RegExp(r'[㐀-䶿一-鿿]');
final RegExp _latinWord = RegExp(r'[A-Za-z]+');
final RegExp _digits = RegExp(r'\d+');

/// Everything one seed decides about a call: who says what and when, how the recognizer's line,
/// the translator and the voice behave, whether the app's voice comes back, what the microphone
/// and the output do by themselves, and when Stop is pressed. The same seed always gives the
/// same plan.
class CallPlan {
  CallPlan._(this.seed);

  factory CallPlan.draw(int seed) => CallPlan._(seed).._draw(math.Random(seed));

  /// A call written by hand for one named case: calm stages, the realtime protocol, no speedups,
  /// nothing of the app's voice heard back. The test sets what its case needs and adds the speech
  /// with [say].
  factory CallPlan.scripted() => CallPlan._(0)
    ..speedups = Speedups.off
    ..eosMs = 400
    ..finalLatencyMs = 0
    ..connectMs = 0
    ..frameMs = 100
    ..stopAtMs = 0
    ..echoMode = EchoMode.none
    ..echoPct = 0
    ..echoDelayMs = 0
    ..repeatPct = 0
    ..voicePace = 1.0
    ..voiceFirstMs = 200
    ..voiceChunkGapMs = 30;

  /// A person says [text] from [atMs] of the call; [ms] is how long it takes them.
  void say(int atMs, String text, Lang lang, {int? ms}) {
    speech.add(Planned(atMs, ms ?? speechMs(text), text, lang.code, PieceKind.person));
    translationOf(text, lang.other);
  }

  final int seed;
  final List<Planned> speech = [];
  final List<Fault> faults = [];

  /// The system takes the microphone from..to (a phone call): no samples then, and none made up
  /// afterwards. With [micReports] the capture says `pause` and `record`, as the real one does
  /// when the system tells it.
  final List<(int, int)> micGaps = [];
  final List<MicEnd> micEnds = [];
  bool micReports = false;

  /// The output the call asks for ('': the system default), and what happens to it.
  String outputDevice = '';
  final List<OutputFault> outputFaults = [];
  final Map<String, MtKind> mt = {};

  /// Keyed by the heard text whose translation the voice speaks.
  final Map<String, VoiceKind> voice = {};

  /// What the Mandarin-pinned re-hearing answers for a sentence in another script: a text, ''
  /// (it hears nothing) or null (it fails).
  final Map<String, String?> rehear = {};

  /// Sentences the recognizer hears and then fails to transcribe.
  final Set<String> unheard = {};
  final Map<String, String> _translations = {};
  final Set<String> _voiceTexts = {};
  final Set<String> _used = {};
  late Speedups speedups;

  /// The DashScope task protocol, as the adapter of `tool/` named [taskModel] speaks it (`fun-asr-realtime` or
  /// `qwen-audio-3.1-asr-flash-streaming`, P1b-5's fix round 2, item I); null: the realtime protocol. A drawn call is
  /// on the realtime protocol: since P1b-5 `lib` has no task adapter, and `tool_task_calls_test.dart` runs the seeds
  /// whose draw is the task protocol ([drewTask]) on `fun-asr-realtime` ([taskProtocol]).
  String? taskModel;
  bool get taskProtocol => taskModel != null;
  set taskProtocol(bool on) => taskModel = on ? 'fun-asr-realtime' : null;

  /// What the seed drew for the protocol (35 in 100): such a call has no final latency and no failed transcription.
  late bool drewTask;
  late int eosMs, finalLatencyMs, connectMs, frameMs, stopAtMs;
  late EchoMode echoMode;
  late int echoPct, echoDelayMs, repeatPct, voiceFirstMs, voiceChunkGapMs;
  late double voicePace;

  /// The words of people and of voices never meet: only a scripted repeat says a voice's words.
  static bool get vocabulariesApart {
    final person = {..._enPerson, ..._zhPerson.split('')};
    final voices = [..._enVoice, ..._enVoiceShort, ..._zhVoice.split(''), ..._zhVoiceShort.split('')];
    return voices.toSet().length == voices.length && !voices.any(person.contains);
  }

  /// Stable across runs and platforms (FNV-1a), unlike [String.hashCode].
  int hash(String text, [int salt = 0]) {
    var h = 0x811c9dc5 ^ (seed * 31 + salt);
    for (final c in text.codeUnits) {
      h = ((h ^ c) * 0x01000193) & 0x7fffffff;
    }
    return h;
  }

  MtKind mtKind(String text) => mt[text] ?? MtKind.ok;

  /// The kind of the sentence whose translation holds [said] (a whole translation or one clause).
  VoiceKind voiceKind(String said) {
    for (final e in _translations.entries) {
      final kind = voice[e.key.substring(3)];
      if (kind != null && e.value.contains(said)) return kind;
    }
    return VoiceKind.ok;
  }

  bool echoes(String said) => switch (echoMode) {
        EchoMode.none => false,
        EchoMode.all => true,
        EchoMode.some => hash(said, 11) % 100 < echoPct,
      };

  /// A person repeats these words of a voice, this long after the voice has ended; null: nobody does.
  int? repeatAfterMs(String said) => hash(said, 12) % 100 < repeatPct ? 1150 + hash(said, 13) % 5000 : null;

  int mtDelayMs(String text) => 120 + hash(text, 21) % 580;
  int mtGapMs(String text) => 30 + hash(text, 22) % 170;
  int slowVoiceMs(String text) => 1000 + hash(text, 23) % 900;

  /// Milliseconds a person takes to say [text].
  int speechMs(String text) =>
      math.max(350, _latinWord.allMatches(text).length * 330 + _han.allMatches(text).length * 210);

  /// Milliseconds of the voice saying [text].
  int voiceMs(String text) {
    final letters = _latinWord.allMatches(text).fold<int>(0, (n, m) => n + m[0]!.length);
    final natural = _han.allMatches(text).length * 200 + letters * 65;
    return (math.max(300, natural * voicePace).round() ~/ 10 * 10).clamp(300, 20000);
  }

  /// The pieces a translation streams in.
  List<String> cut(String answer) {
    final n = 1 + hash(answer, 31) % 4;
    final most = math.max<int>(1, answer.length - 1);
    final cuts = [0, ...{for (var i = 1; i < n; i++) 1 + hash(answer, 31 + i) % most}.toList()..sort(), answer.length];
    return [
      for (var i = 1; i < cuts.length; i++)
        if (cuts[i] > cuts[i - 1]) answer.substring(cuts[i - 1], cuts[i]),
    ];
  }

  /// The translation of [text], the same for every request of it and of no other text in this call.
  String translationOf(String text, Lang to) => _translations['${to.code}:$text'] ??= _newTranslation(text, to);

  String _newTranslation(String text, Lang to) {
    for (var salt = 0;; salt++) {
      final t = _compose(text, to, math.Random(hash(text, 100 + salt)), short: salt < 8);
      if (_voiceTexts.add(t)) return t;
    }
  }

  /// A word or two get a short answer, one word of the short list, while that list has words no
  /// other answer used ([short]); then, as every other text, an answer of four words or more.
  String _compose(String text, Lang to, math.Random r, {required bool short}) {
    final zh = to == Lang.zh;
    final han = _han.allMatches(text).length, words = _latinWord.allMatches(text).length;
    final figures = [for (final m in _digits.allMatches(text)) m[0]!];
    String pick(Object from) =>
        from is String ? from[r.nextInt(from.length)] : (from as List<String>)[r.nextInt(from.length)];
    if (short && han + words <= 2 && figures.isEmpty) {
      return zh ? '${pick(_zhVoiceShort)}${pick(_zhVoiceShort)}。' : '${_capital(pick(_enVoiceShort))}.';
    }
    final units = (zh ? (words * 1.7 + han) : (han / 1.7 + words)).round().clamp(4, zh ? 60 : 40);
    final clauses = <String>[];
    for (var left = units; left > 0;) {
      final n = left <= 9 ? left : math.min(left - 4, 4 + r.nextInt(6));
      final parts = [for (var i = 0; i < n; i++) pick(zh ? _zhVoice : _enVoice)];
      if (clauses.isEmpty) parts.addAll(figures);
      clauses.add(parts.join(zh ? '' : ' '));
      left -= n;
    }
    return zh ? '${clauses.join('，')}。' : '${_capital(clauses.join(', '))}.';
  }

  static String _capital(String s) => s[0].toUpperCase() + s.substring(1);

  String _fresh(String Function() make) {
    for (;;) {
      final t = make();
      if (_used.add(t)) return t;
    }
  }

  String _en(math.Random r, int words, {String insert = ''}) => _fresh(() {
        final w = [for (var i = 0; i < words; i++) _enPerson[r.nextInt(_enPerson.length)]];
        if (insert.isNotEmpty) w.insert(r.nextInt(w.length + 1), insert);
        return '${_capital(w.join(' '))}${r.nextInt(5) == 0 ? '?' : '.'}';
      });

  String _zh(math.Random r, int chars, {String insert = ''}) => _fresh(() {
        final c = [for (var i = 0; i < chars; i++) _zhPerson[r.nextInt(_zhPerson.length)]];
        if (chars >= 10) c.insert(4 + r.nextInt(chars - 6), '，');
        if (insert.isNotEmpty) c.insert(r.nextInt(c.length + 1), insert);
        return '${c.join()}${r.nextInt(6) == 0 ? '？' : '。'}';
      });

  void _draw(math.Random r) {
    speedups = r.nextInt(10) < 7 ? const Speedups() : Speedups.off;
    drewTask = r.nextInt(100) < 35; // the protocol: [taskProtocol]; each seed draws what it drew before P1b-5
    eosMs = const [300, 400, 400, 600][r.nextInt(4)];
    finalLatencyMs = drewTask ? 0 : const [0, 0, 40, 120][r.nextInt(4)];
    connectMs = const [0, 0, 40, 250][r.nextInt(4)];
    frameMs = r.nextInt(4) == 0 ? 80 : 100;
    final e = r.nextInt(100);
    echoMode = e < 50 ? EchoMode.none : (e < 85 ? EchoMode.some : EchoMode.all);
    echoPct = 20 + r.nextInt(60);
    echoDelayMs = const [0, 60, 180, 350][r.nextInt(4)];
    repeatPct = const [0, 0, 25, 25, 60][r.nextInt(5)];
    voicePace = const [0.6, 0.8, 1.0, 1.0, 1.3, 1.8][r.nextInt(6)];
    voiceFirstMs = 150 + r.nextInt(300);
    voiceChunkGapMs = 20 + r.nextInt(40);
    final calm = r.nextBool();

    final lengths = r.nextInt(10);
    final target = lengths < 4
        ? 15000 + r.nextInt(30000)
        : (lengths < 8 ? 45000 + r.nextInt(75000) : 120000 + r.nextInt(120000));
    final longAfter = r.nextInt(100) < 15 ? r.nextInt(10) : -1;
    final pauses = <(int, int)>[];
    final others = _otherScripts.toList()..shuffle(r);
    var t = 500 + r.nextInt(2500);
    var side = r.nextBool() ? Lang.en : Lang.zh;
    for (var spoken = 0; spoken < target && speech.length < 80;) {
      final en = side == Lang.en;
      final k = r.nextInt(100);
      var kind = PieceKind.person;
      var label = r.nextInt(20) == 0 ? '' : side.code;
      final String text;
      int? ms;
      if (k < 10) {
        text = en ? _en(r, 1) : _zh(r, 2);
        ms = 300 + r.nextInt(400);
      } else if (k < 16) {
        text = en ? _en(r, 24 + r.nextInt(20)) : _zh(r, 40 + r.nextInt(28));
      } else if (k < 18) {
        text = en ? _en(r, 48 + r.nextInt(9)) : _zh(r, 75 + r.nextInt(14));
      } else if (k < 21) {
        (text, kind, label, ms) = (_tags[r.nextInt(_tags.length)], PieceKind.tag, '', 400 + r.nextInt(500));
      } else if (k < 24 && others.isNotEmpty) {
        final (words, code) = others.removeLast();
        (text, kind, label, ms) = (words, PieceKind.other, r.nextBool() ? code : '', 1200 + r.nextInt(1300));
        final answer = r.nextInt(20);
        rehear[text] = answer < 17 ? _zh(r, 5 + r.nextInt(8)) : (answer < 19 ? '' : null);
      } else if (k < 32) {
        final at = r.nextInt(40);
        text = en
            ? _en(r, 4 + r.nextInt(5), insert: _zhPerson.substring(at, at + 2 + r.nextInt(2)))
            : _zh(r, 5 + r.nextInt(5), insert: _capital(_enPerson[r.nextInt(_enPerson.length)]));
      } else if (k < 40) {
        final figure = '${const [3, 12, 48, 250, 1500][r.nextInt(5)]}';
        text = en ? _en(r, 4 + r.nextInt(6), insert: figure) : _zh(r, 5 + r.nextInt(8), insert: figure);
        ms = speechMs(text) + 350;
      } else {
        text = en ? _en(r, 3 + r.nextInt(10)) : _zh(r, 4 + r.nextInt(15));
      }
      if (kind == PieceKind.person && r.nextInt(70) == 0) label = const ['ko', 'ja', 'yue'][r.nextInt(3)];
      ms ??= speechMs(text);
      speech.add(Planned(t, ms, text, label, kind));
      if (kind == PieceKind.person) translationOf(text, side.other);
      var gap = _gap(r, ms);
      if (speech.length - 1 == longAfter) {
        gap = 61000 + r.nextInt(64000);
        pauses.add((t + ms, t + ms + gap));
      } else {
        spoken += ms + math.max(gap, 0);
      }
      t += ms + gap;
      if (r.nextInt(100) < 65) side = side.other;
    }
    final end = speech.last.atMs + speech.last.ms;
    stopAtMs = r.nextInt(100) < 55 ? end + 3000 + r.nextInt(6000) : 1000 + r.nextInt(end + 2000);

    if (!calm) {
      for (final p in speech.where((p) => p.kind == PieceKind.person)) {
        final m = r.nextInt(100), v = r.nextInt(100);
        if (m >= 80) {
          mt[p.text] = switch (m) {
            < 86 => MtKind.slow,
            < 90 => MtKind.failOnce,
            < 93 => MtKind.slowOnce,
            < 95 => MtKind.failAll,
            < 97 => MtKind.late,
            < 98 => MtKind.never,
            _ => MtKind.breaks,
          };
        }
        if (v >= 84) {
          voice[p.text] = switch (v) {
            < 88 => VoiceKind.slowFirst,
            < 91 => VoiceKind.failOnce,
            < 93 => VoiceKind.silentOnce,
            < 95 => VoiceKind.failAll,
            < 96 => VoiceKind.silentAll,
            < 99 => VoiceKind.breaks,
            _ => VoiceKind.empty,
          };
        }
        if (!drewTask && r.nextInt(100) == 0) unheard.add(p.text);
      }
    }

    // The recognizer's line: drops anywhere, in the middle of a sentence, and more than 60 s into a
    // long pause; some come twice in a row or with failed tries to connect. Faults lie at least 20 s
    // apart, so one is over (12 s at most) before the next begins.
    final times = <int>[];
    final n = r.nextInt(100);
    for (var i = n < 35 ? 0 : (n < 65 ? 1 : 2 + r.nextInt(4)); i > 0; i--) {
      final how = r.nextInt(4);
      if (how == 0) {
        final p = speech[r.nextInt(speech.length)];
        times.add(p.atMs + r.nextInt(p.ms));
      } else if (how == 1 && pauses.isNotEmpty) {
        final (from, to) = pauses[r.nextInt(pauses.length)];
        times.add(from + 60500 + r.nextInt(to - from - 60400));
      } else {
        times.add(500 + r.nextInt(math.max(1, stopAtMs - 500)));
      }
    }
    if (pauses.isNotEmpty && r.nextInt(100) < 60) {
      // The case of item 2: a drop late in the long pause, and another in a sentence after it.
      final (from, to) = pauses.first;
      times.add(from + 60500 + r.nextInt(to - from - 60400));
      final later = speech.where((p) => p.atMs > to + 20000).toList();
      if (later.isNotEmpty) times.add(later.first.atMs + later.first.ms ~/ 2);
    }
    times.sort();
    var last = -20000;
    for (final at in times) {
      if (at - last < 20000) continue;
      last = at;
      faults.add(Fault(at,
          failConnects: r.nextInt(10) < 7 ? 0 : 1 + r.nextInt(3),
          againAfterMs: r.nextInt(10) < 7 ? -1 : const [0, 30, 250, 1200][r.nextInt(4)],
          withError: r.nextInt(4) == 0));
    }
    _drawDevices(r);
  }

  /// The devices, drawn last, so that everything else in a seed's call is what it was before they
  /// were added. Six calls in ten have no device fault. A fault is over before the next of its
  /// device begins, and its times are odd: none falls on one of the app's own checks, which come
  /// on the second.
  void _drawDevices(math.Random r) {
    outputDevice = r.nextInt(3) == 0 ? 'dev-buds' : '';
    micReports = r.nextBool();
    if (r.nextInt(10) < 6) return;
    // Half the time: in the next thing somebody says, or up to [tail] ms after it.
    int place(int t, int tail) {
      final next = speech.where((p) => p.atMs >= t).firstOrNull;
      return (next == null || r.nextBool() ? t : next.atMs + r.nextInt(next.ms + tail)) | 1;
    }

    if (r.nextInt(4) != 0) {
      // One call in eight gets nothing from its microphone at first.
      if (r.nextInt(8) == 0) micGaps.add((1, 1 + const [900, 2400, 5200][r.nextInt(3)] + 2 * r.nextInt(300)));
      final from = micGaps.isEmpty ? 1500 : micGaps.last.$2 + 8000;
      for (var t = from + r.nextInt(15000); t < stopAtMs && micGaps.length + micEnds.length < 6;) {
        t = place(t, 1500);
        if (r.nextInt(10) < 6) {
          final ms = const [700, 1300, 2600, 4200, 9000, 31000, 72000][r.nextInt(7)] + 2 * r.nextInt(500);
          micGaps.add((t, t + ms));
          t += ms;
        } else {
          final fails = r.nextInt(3) == 0 ? 1 + r.nextInt(3) : 0, again = r.nextInt(4) == 0 ? r.nextInt(70) : -1;
          micEnds.add(MicEnd(t, withError: r.nextBool(), failStarts: fails, againMs: again));
          t += fails * 5000 + (again < 0 ? 0 : 5100);
        }
        t += 8000 + r.nextInt(45000);
      }
    }
    if (r.nextInt(4) != 0) {
      if (r.nextInt(12) == 0) outputFaults.add(OutputFault(0, awayMs: 1 + 10 * r.nextInt(2500)));
      for (var t = (outputFaults.isEmpty ? 2000 : 40000) + r.nextInt(15000); t < stopAtMs && outputFaults.length < 5;) {
        t = place(t, 4000);
        final moved = r.nextInt(4) == 0, long = const [0, 0, 2500, 7000, 12000, 26000, 45000][r.nextInt(7)];
        final away = moved || long == 0 ? 0 : long + 10 * r.nextInt(100);
        outputFaults.add(OutputFault(t, awayMs: away, moved: moved));
        t += away + 10000 + r.nextInt(45000);
      }
    }
  }

  /// The pause after an utterance of [ms]: a change of side within 300 ms, both at once (the
  /// next one begins before this one ends), or a pause of up to 50 s.
  int _gap(math.Random r, int ms) {
    final g = r.nextInt(100);
    if (g < 4) return -math.min(ms ~/ 2, 100 + r.nextInt(500));
    if (g < 18) return r.nextInt(300);
    if (g < 40) return 300 + r.nextInt(600);
    if (g < 80) return 900 + r.nextInt(2600);
    if (g < 93) return 3500 + r.nextInt(11500);
    return 15000 + r.nextInt(35000);
  }
}
