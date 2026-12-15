/// P1b-4: the choice by the rule of PLAN-DETAIL ("How P1b chooses"), from the scored runs of `tool/measure.dart`.
/// - **Recognizer:** heard twice (two runs each, by design: a recognizer with fewer or more stops the tool with an
///   error naming it, so the run is made again rather than scored). Eligible only with the right language on every
///   full sentence, where a miss counts only when both runs miss that clip (a turn with no sentence is a miss: it did
///   not get the right language); and with each run clearing its floors (the coordinator's reading: a floor is a
///   minimum each hearing of the clips must meet): wrong words or characters under 10% of the script's units, and a
///   wrong figure in at most 1 of the sentences with figures. Ranked by the fewest wrong languages on the short
///   replies and the mixed sentences (a mixed one passes in either language), then the fewest wrong figures (the
///   figures missing or added, not the sentences), then the fewest wrong units (each summed over the two runs), then
///   the faster median final text over both runs' turns, by [rankByTime].
/// - **Voice:** a voice that does not clear its floor is not eligible: every sentence voiced, each at least half the
///   length its text needs and at most twice it plus 0.5 s (the coordinator's decision 1), with half its 100 ms frames
///   above -50 dBFS and not cut off. Then the faster median first audio (from its first request), by [rankByTime];
///   the HTTPS voice is listed first, v1's path.
/// - **Translator:** at most 2 mistranslated sentences of the 36 (the three's vote: a sentence counts with two votes),
///   then the fewest mistranslated, then the fewest figure differences by step 1, and a tie to the chat model (between
///   the two MT models, to the one listed first in section 3: the builder's reading, the plan names no such tie).
library;

const List<String> recognizerOrder = ['qwen3-asr-flash-realtime', 'qwen-audio-3.1-asr-flash-streaming',
    'fun-asr-realtime'];
const List<String> voiceOrder = ['qwen3-tts-flash', 'qwen3-tts-flash-realtime'];
const String chatTranslator = 'qwen3.8-flash';
const List<String> translatorOrder = ['qwen-mt-lite', 'qwen-mt-flash', chatTranslator];
const int tieMs = 50;

/// One recognizer run as the choice reads it.
class RecognizerRun {
  RecognizerRun({required this.fullMisses, required this.replyMisses, required this.figureWrong,
      required this.figureErrors, required this.unitErrors, required this.scriptUnits, required this.figureSentences,
          required this.finals});

  /// Turns of the full sentences whose language was wrong (or that got no sentence).
  final Set<int> fullMisses;

  /// [figureWrong]: sentences with a wrong figure (the floor); [figureErrors]: the wrong figures (the ranking).
  final int replyMisses, figureWrong, figureErrors, unitErrors, scriptUnits, figureSentences;

  /// Each turn's final-text time.
  final List<int> finals;

  bool get clearsFloors => unitErrors * 10 < scriptUnits && figureWrong <= 1;
}

/// The median by nearest rank.
int medianOf(List<int> v) => ([...v]..sort())[((v.length / 2).ceil() - 1).clamp(0, v.length - 1)];

/// [models] best first: by [counts] (fewer first, in their order), and among those equal on every count by time, the
/// coordinator's reading of the tie (PLAN-DETAIL, "The repeated run"): the fastest [median] and every median within
/// [tieMs] of it tie, and of these the one listed first in [order] goes first; the rest are ranked the same way after
/// it. So 1,000, 960 and 920 ms, in that order of section 3, rank 960, 920, 1,000. A model with no time left (a null
/// [median]: every one stalled) ranks after those equal to it on the counts that have a time (fix round 2, point 6).
List<String> rankByTime(Iterable<String> models, List<int Function(String)> counts, int? Function(String) median,
    List<String> order) {
  int place(String m) => order.contains(m) ? order.indexOf(m) : order.length;
  final left = [...models], ranked = <String>[];
  while (left.isNotEmpty) {
    var best = [left.first];
    for (final m in left.skip(1)) {
      final c = [for (final f in counts) f(m).compareTo(f(best.first))].firstWhere((c) => c != 0, orElse: () => 0);
      if (c < 0) best = [m];
      if (c == 0) best.add(m);
    }
    final timed = best.where((m) => median(m) != null).toList();
    final fastest = timed.isEmpty ? null : timed.map((m) => median(m)!).reduce((a, b) => a < b ? a : b);
    final next = ((fastest == null ? best : timed.where((m) => median(m)! - fastest <= tieMs)).toList()
          ..sort((a, b) => place(a) - place(b)))
        .first;
    ranked.add(next);
    left.remove(next);
  }
  return ranked;
}

/// The median of [v], or null when it is empty (every time stalled).
int? medianOrNull(List<int> v) => v.isEmpty ? null : medianOf(v);

/// The verdict's note for an eligible model with no time left: [rankByTime] ranks the counts first, as the plan does,
/// so such a model ranks after the timed ones equal to it on the counts, and before any that is worse on them (P1b-5,
/// step 0, point 5).
const String noTime =
    'eligible; no time left (every one stalled): ranks after the timed models that are equal to it on the counts';

/// Each recognizer's verdict and the ranking of the eligible ones, best first. Throws [StateError] naming every
/// recognizer that has not exactly two runs.
({Map<String, String> verdicts, List<String> ranking}) chooseRecognizer(Map<String, List<RecognizerRun>> runs) {
  final notTwo = [for (final MapEntry(key: m, value: rs) in runs.entries) if (rs.length != 2) '$m (${rs.length} runs)'];
  if (notTwo.isNotEmpty) throw StateError('each recognizer is heard in two runs; not so: ${notTwo.join(', ')}');
  final verdicts = <String, String>{};
  final eligible = <String>[];
  for (final MapEntry(key: model, value: rs) in runs.entries) {
    final missedTwice = rs[0].fullMisses.intersection(rs[1].fullMisses);
    final why = [
      if (missedTwice.isNotEmpty)
          'wrong language on full sentences in both runs: turns ${missedTwice.toList()..sort()}',
      for (final (i, r) in rs.indexed)
        if (!r.clearsFloors) 'run ${i + 1} under a floor (${r.unitErrors} of ${r.scriptUnits} units, '
            '${r.figureWrong} sentences with a wrong figure)',
    ];
    int? median(String m) => medianOrNull([for (final r in runs[m]!) ...r.finals]);
    verdicts[model] = why.isNotEmpty ? why.join('; ') : median(model) == null ? noTime : 'eligible';
    if (why.isEmpty) eligible.add(model);
  }
  int Function(String) sum(int Function(RecognizerRun) f) => (m) => runs[m]!.fold(0, (n, r) => n + f(r));
  final ranking =
      rankByTime(eligible, [sum((r) => r.replyMisses), sum((r) => r.figureErrors), sum((r) => r.unitErrors)],
      (m) => medianOrNull([for (final r in runs[m]!) ...r.finals]), recognizerOrder);
  return (verdicts: verdicts, ranking: ranking);
}

/// One voice run as the choice reads it.
class VoiceRun {
  VoiceRun({required this.voiced, required this.sentences, required this.clearing, required this.firstAudio});

  /// Sentences given to the voice (each row, and each turn with none: fix round 2, point 1), those voiced, and those
  /// whose voice clears the floor.
  final int voiced, sentences, clearing;
  final List<int> firstAudio;
  bool get clearsFloor => voiced == sentences && clearing == sentences;
}

({Map<String, String> verdicts, List<String> ranking}) chooseVoice(Map<String, VoiceRun> runs) {
  final verdicts = {
    for (final MapEntry(key: m, value: r) in runs.entries)
      m: !r.clearsFloor
          ? 'under its floor: ${r.voiced} of ${r.sentences} voiced, ${r.clearing} clear it'
          : r.firstAudio.isEmpty
              ? noTime
              : 'eligible',
  };
  final eligible = [for (final m in runs.keys) if (runs[m]!.clearsFloor) m];
  return (verdicts: verdicts,
      ranking: rankByTime(eligible, const [], (m) => medianOrNull(runs[m]!.firstAudio), voiceOrder));
}

/// The translators with [mistranslated] (the vote's count per model) and [figureDiffs] (step 1), best first; those
/// over the floor of 2 are left out. Without a vote's count a translator is not ranked.
List<String> chooseTranslator(Map<String, int> mistranslated, Map<String, int> figureDiffs) {
  final eligible = [for (final m in figureDiffs.keys) if ((mistranslated[m] ?? 99) <= 2) m];
  eligible.sort((a, b) {
    final c = mistranslated[a]!.compareTo(mistranslated[b]!);
    if (c != 0) return c;
    final d = figureDiffs[a]!.compareTo(figureDiffs[b]!);
    if (d != 0) return d;
    final e = (a == chatTranslator ? 0 : 1).compareTo(b == chatTranslator ? 0 : 1);
    return e != 0 ? e : translatorOrder.indexOf(a).compareTo(translatorOrder.indexOf(b)); // two MT models: section 3
  });
  return eligible;
}
