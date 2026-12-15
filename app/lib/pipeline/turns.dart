import 'dart:math' as math;

import 'clock.dart';
import 'figures.dart';
import 'language.dart';
import 'stages.dart';
import 'usage.dart';

/// Where one sentence is. The last three are final: every sentence ends in exactly one of them.
enum SentenceState {
  /// Outside the pair: being heard again with the Mandarin pin.
  rehearing,
  translating,

  /// The translation is on screen and its voice is requested.
  voicing,

  /// Its voice is queued or playing.
  speaking,
  played,

  /// The translation is on screen but was not spoken.
  textOnly,
  notTranslated,
}

extension SentenceStateInfo on SentenceState {
  bool get isFinal =>
      this == SentenceState.played || this == SentenceState.textOnly || this == SentenceState.notTranslated;

  /// The journal's name for the state.
  String get code => switch (this) {
        SentenceState.textOnly => 'text_only',
        SentenceState.notTranslated => 'not_translated',
        _ => name,
      };
}

/// Figures in either text, as figures.dart reads them: digits, number words, numerals (an article such as "one" or
/// 一个 is none).
bool textHasFigures(String heard, String? translation) => hasFigures(heard) || hasFigures(translation ?? '');

/// The figure reader only understands English and Mandarin.
String? figureMark(Map<String, Object?> s) => switch (s) {
      {'detected_lang': 'ko' || 'off_pair'} => null,
      {'figures': {'verdict': 'differ'}} => 'Figures differ',
      {'figures': Map<String, Object?>()} => null,
      _ => textHasFigures('${s['heard_text'] ?? ''}', s['translated_text']?.toString()) ? 'figures pending' : null,
    };

/// One sentence as the recognizer finished it. The id is local (`s1`, `s2`, ...).
class Sentence {
  Sentence({required this.id, required this.lang, required this.heard, required this.startSample,
      required this.endSample, required this.speechEndMs, this.label, this.voiceConsents,
      this.boundTurn, this.resolveRehear, this.standalone = false, this.startsTurn = false, this.hearingKey});

  final Set<Lang>? voiceConsents;
  BoundTurn? boundTurn;
  BoundTurn? Function(Lang lang)? resolveRehear;
  final bool standalone;
  final bool startsTurn;
  final Object? hearingKey;

  final String id;
  Lang lang;
  String heard;
  final String? label;
  final int startSample;
  int endSample;

  /// Session milliseconds when the speech ended (journal: `speech_end_mono_ms`).
  int speechEndMs;
  String turnId = '';
  String? translation;

  /// The complete clauses that have come while the translation streams: on the card until it is
  /// whole, never in the journal.
  String? arriving;
  SentenceState state = SentenceState.translating;

  /// Why a sentence is text only or not translated (`backlog`, `voice_timeout`, `stopped`, ...).
  String? reason;
  bool reheard = false;
  String? detectedLang;
  bool get supportsFigures => detectedLang != 'ko' && detectedLang != 'off_pair';
  String? speakerId, speakerLabel;
  bool speakerChecked = false;
  bool overlapFlag = false;

  // Pending checks impose no boundary. A checked but unidentified voice has its own partition.
  String? get _speakerKey => speakerId ?? (speakerChecked ? '' : null);

  /// Its translation was cut in mid-sentence (the journal's `translation_broken`): shown as it came, marked red.
  bool translationBroken = false;

  /// How its voice ended while its translation was still arriving; it becomes final so when the translation is in.
  (SentenceState, String?)? voiceEnded;
  int? firstTextMs;
  int? firstAudioMs;

  /// What the stages used for this sentence, written to the journal when it is final.
  final StageUsage usage = StageUsage();

  /// Step 1 of the figure check, once the translation is final and the check has run.
  FigureCheck? figures;
  (String, bool)? _figuresIn;

  /// Figures in the heard text or the translation; kept per text, as the screen asks on every frame.
  bool get hasFigures {
    if (!supportsFigures) return false;
    final text = '$heard\n${translation ?? ''}';
    if (_figuresIn?.$1 != text) _figuresIn = (text, textHasFigures(heard, translation));
    return _figuresIn!.$2;
  }
}

/// One card: sentences of one side with gaps under the join gap.
class Turn {
  Turn(this.id, this.lang, this.endSample);

  final String id;
  final Lang lang;
  final List<Sentence> sentences = [];
  int endSample;

  void add(Sentence s) {
    sentences.add(s);
    s.turnId = id;
    endSample = math.max(endSample, s.endSample);
  }

  void _recomputeEnd() => endSample = sentences.map((s) => s.endSample).reduce(math.max);

  int get speaker => lang.speaker;
  String? get speakerId => sentences.map((s) => s.speakerId).nonNulls.firstOrNull;
  String? get speakerLabel => sentences.map((s) => s.speakerLabel).nonNulls.firstOrNull;
  bool get hasOverlap => sentences.any((s) => s.overlapFlag);
  String get heard => joinSentences(sentences.map((s) => s.heard), lang);
  String get translation =>
      joinSentences(sentences.map((s) => s.translation ?? s.arriving).whereType<String>(), lang.other);
}

/// Mandarin sentences join without spaces, English ones with a space.
String joinSentences(Iterable<String> parts, Lang lang) =>
    parts.where((p) => p.isNotEmpty).join(lang == Lang.zh ? '' : ' ');

/// Live text of the sentence being spoken, on the side its words point to.
class LivePartial {
  const LivePartial(this.text, this.lang, this.startSample, {this.offPair = false, this.socketLang});

  final String text;
  final Lang lang;
  final int startSample;
  final Lang? socketLang;

  /// Its script or label is outside the pair (it shows on the Chinese side).
  final bool offPair;
}

/// The cards of a call. Only the newest [maxTurns] stay in memory; the journal keeps them all.
class TurnBook {
  TurnBook({this.maxTurns = 120, this.joinGapMs = 1500, this.onRegroup});

  final int maxTurns;
  final int joinGapMs;
  final void Function(Sentence)? onRegroup;

  /// Where the samples lie in time, so that a microphone gap counts in the join gap; set by the session.
  late final SampleClock samples;
  final List<Turn> turns = [];
  int _sentenceCount = 0, _turnCount = 0, _emptied = 0;
  LivePartial? partial;
  Lang? lastLang, _before;

  int get totalSentences => _sentenceCount;

  /// The cards that hold sentences, as History and the export count them: a card [move] left empty is not one.
  int get totalTurns => _turnCount - _emptied;
  int get sentencesInMemory => turns.fold(0, (n, t) => n + t.sentences.length);

  String nextSentenceId() => 's${++_sentenceCount}';

  Turn _insert(int index, Sentence first) {
    final turn = Turn('t${++_turnCount}', first.lang, first.endSample);
    turns.insert(index, turn);
    return turn;
  }

  bool _joins(Turn turn, Sentence s) {
    if (s.startsTurn || s.standalone || turn.sentences.last.standalone ||
        turn.lang != s.lang || !_withinGap(turn, s.startSample)) {
      return false;
    }
    final key = s._speakerKey;
    return key == null || turn.sentences.every((x) => x._speakerKey == null || x._speakerKey == key);
  }

  int _turnIndex(Sentence s) => turns.indexWhere((t) => t.id == s.turnId && t.sentences.contains(s));

  bool assignSpeaker(Sentence s, String speakerId, String label, {bool overlap = false}) {
    final index = _turnIndex(s);
    if (index < 0) return false;
    s..speakerChecked = true..speakerId = speakerId..speakerLabel = label..overlapFlag = s.overlapFlag || overlap;
    _splitBySpeaker(turns[index], index);
    return true;
  }

  /// Returns whether finishing this check separated any cards.
  bool markSpeakerUnknown(Sentence s, {bool overlap = false}) {
    final index = _turnIndex(s);
    if (index < 0) return false;
    s..speakerChecked = true..overlapFlag = s.overlapFlag || overlap;
    return _splitBySpeaker(turns[index], index);
  }

  /// Keep the original ID for the prefix and issue one journal correction per moved sentence.
  bool _splitBySpeaker(Turn turn, int index) {
    var current = turn, at = index;
    String? previous;
    var cut = turn.sentences.length;
    for (final (i, x) in turn.sentences.indexed) {
      final id = x._speakerKey;
      if (id != null && previous != null && id != previous) {
        if (current == turn) cut = i;
        current = _insert(++at, x);
      }
      if (id != null) previous = id;
      if (current != turn) {
        current.add(x);
        onRegroup?.call(x);
      }
    }
    if (current == turn) return false;
    turn.sentences.removeRange(cut, turn.sentences.length);
    turn._recomputeEnd();
    _trim();
    return true;
  }

  void renameSpeaker(String speakerId, String label) {
    for (final t in turns) {
      for (final s in t.sentences) {
        if (s.speakerId == speakerId) s.speakerLabel = label;
      }
    }
  }

  /// Place by capture onset, keeping arrival order at ties. A late interjection can split an existing card.
  Turn place(Sentence s) {
    var index = turns.length;
    while (index > 0 && turns[index - 1].sentences.first.startSample > s.startSample) {
      index--;
    }
    final prev = index == 0 ? null : turns[index - 1];
    final cut = prev != null && prev.sentences.last.startSample > s.startSample
        ? prev.sentences.indexWhere((x) => x.startSample > s.startSample) : null;
    return _insertChronological(s, index, cut);
  }

  // Insert before turns[index]. If the preceding card straddles this position, re-place its suffix too.
  Turn _insertChronological(Sentence s, int index, int? cut) {
    final prev = index == 0 ? null : turns[index - 1];
    final suffix = <Sentence>[];
    if (prev != null && cut != null) {
      suffix.addAll(prev.sentences.getRange(cut, prev.sentences.length));
      prev.sentences.removeRange(cut, prev.sentences.length);
      prev._recomputeEnd();
    }
    final turn = prev != null && _joins(prev, s) ? prev : _insert(index++, s);
    turn.add(s);
    var next = turn;
    for (final x in suffix) {
      if (!_joins(next, x)) next = _insert(index++, x);
      final oldId = x.turnId;
      next.add(x);
      if (x.turnId != oldId) onRegroup?.call(x);
    }
    final last = turns.last;
    _before = last.sentences.last == s ? lastLang :
        last.sentences.length > 1 ? last.lang : turns.elementAtOrNull(turns.length - 2)?.lang;
    lastLang = last.lang;
    _trim();
    return turn;
  }

  void _trim() {
    while (turns.length > maxTurns) {
      turns.removeAt(0);
    }
  }

  /// Change sides at the original capture position, including arrival order at tied onsets.
  /// Only an evicted sentence can no longer move.
  bool move(Sentence s, Lang lang) {
    final index = turns.indexWhere((t) => t.id == s.turnId);
    if (index < 0) return false;
    final old = turns[index], at = old.sentences.indexOf(s);
    if (at < 0) return false;
    if (s.lang == lang) return true;
    old.sentences.removeAt(at);
    if (old.sentences.isEmpty) {
      turns.removeAt(index);
      _emptied++;
    } else {
      old._recomputeEnd();
    }
    final cut = at > 0 && at < old.sentences.length ? at : null;
    _insertChronological(s..lang = lang, at == 0 ? index : index + 1, cut);
    return true;
  }

  /// [s] repeated the app's voice: while it is the call's last sentence, the last language is the one before it again.
  void echoed(Sentence s) => lastLang = turns.lastOrNull?.sentences.lastOrNull == s ? _before : lastLang;

  void setPartial(String text, {String? label, required int startSample, Lang? fallback, Lang? socketLang}) {
    final defaultLang = fallback ?? lastLang;
    final d = decideLanguage(text, label: label, fallback: defaultLang);
    partial = d.verdict == Verdict.empty
        ? null
        : LivePartial(text, d.lang ?? (d.verdict == Verdict.offPair ? Lang.zh : defaultLang ?? Lang.en), startSample,
            offPair: d.verdict == Verdict.offPair, socketLang: socketLang);
  }

  /// Whether the live partial continues the last card (otherwise it shows as a new card).
  bool partialJoinsLast() {
    final p = partial;
    if (p == null || turns.isEmpty || turns.last.sentences.last.standalone) return false;
    return turns.last.lang == p.lang && _withinGap(turns.last, p.startSample);
  }

  bool _withinGap(Turn turn, int start) {
    final gap = samples.msOfSample(start) - samples.msOfSample(turn.endSample, end: true);
    return start >= turn.sentences.last.startSample && gap < joinGapMs;
  }

  /// The translator's context for [s]: the earlier sentences of its card and the cards before,
  /// at most [n] cards, oldest first.
  List<ContextTurn> contextFor(Sentence s, {int n = 6}) {
    final out = <ContextTurn>[];
    for (var i = turns.length - 1; i >= 0 && out.length < n; i--) {
      final t = turns[i];
      final before = t.sentences.where((x) => x.startSample < s.startSample);
      if (before.isEmpty) continue;
      out.add(ContextTurn(
        t.lang,
        joinSentences(before.map((x) => x.heard), t.lang),
        joinSentences(before.map((x) => x.translation).whereType<String>(), t.lang.other),
      ));
    }
    return out.reversed.toList();
  }
}
