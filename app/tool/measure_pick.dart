/// P1b-4: the choice from the scored runs' maps (`measure.dart`'s `scoreCall`), by the rule of `measure_choice.dart`.
/// Moved from `measure.dart` unchanged in P1b-5's fix round 2, to make room.
library;

import 'measure_choice.dart';
import 'replay_engine.dart' show overLimit;

/// The choice, as far as the scores of [runs] and the vote's counts ([votes]) give it. Throws [StateError] when a
/// recognizer has not two runs or a stage has runs but a model of its section-3 order has none and is not in
/// [unmeasured] (fix round 2, point 9; P1b-5, point 2: every such model in one message, with its runs), when a model
/// of [unmeasured] has runs or is not of section 3, or when a key of [votes] is not a translator of the runs. A model
/// of [unmeasured] (model to reason) is "not measured: REASON" in its stage's verdicts. A stage with no run at all is
/// said so. A turn's value that a stall held up is left out of its median: only when the stall overlapped the row
/// that value comes from (`stalled_values`; P1b-5's fix round 2, item D: `final_ms` is the last row's,
/// `first_audio_ms` the first row's).
Map<String, Object?> choiceOf(List<Map<String, Object?>> runs, Map<String, int> votes,
    {Map<String, String> unmeasured = const {}}) {
  final rec = <String, List<RecognizerRun>>{};
  final voices = <String, VoiceRun>{};
  final figureDiffs = <String, int>{};
  List<Map<String, Object?>> turnsOf(Map<String, Object?> r, String value) => [
        for (final t in (r['turns'] as List<Object?>).cast<Map<String, Object?>>())
          if (!((t['stalled_values'] as List<Object?>?)?.contains(value) ?? false)) t,
      ];
  for (final r in runs) {
    final model = r['model'] as String;
    switch (r['stage']) {
      case 'recognizer':
        (rec[model] ??= []).add(RecognizerRun(
            fullMisses: {...(r['full_wrong_language'] as List<Object?>).cast<int>()},
            replyMisses: (r['reply_or_mixed_wrong_language'] as List<Object?>).length,
            figureWrong: (r['figures_wrong'] as List<Object?>).length,
            figureErrors: r['figure_errors'] as int,
            unitErrors: r['unit_errors'] as int,
            scriptUnits: r['script_units'] as int,
            figureSentences: r['figure_sentences'] as int,
            finals: [for (final t in turnsOf(r, 'final_ms')) t['final_ms'] as int? ?? overLimit]));
      case 'voice':
        voices[model] = VoiceRun(
            voiced: r['voiced'] as int,
            sentences: r['voice_sentences'] as int,
            clearing: r['voices_clearing_floor'] as int,
            firstAudio: [for (final t in turnsOf(r, 'first_audio_ms')) t['first_audio_ms'] as int? ?? overLimit]);
      case 'translator':
        figureDiffs[model] = (r['translation_figure_differences'] as List<Object?>).length;
    }
  }
  final strange = [for (final m in votes.keys) if (!figureDiffs.containsKey(m)) m];
  if (strange.isNotEmpty) {
    throw StateError(
        'the votes name ${strange.join(', ')}, not a translator of the runs (${figureDiffs.keys.join(', ')})');
  }
  final measured = {...rec.keys, ...voices.keys, ...figureDiffs.keys};
  final named = [
    for (final m in unmeasured.keys)
      if (measured.contains(m)) '$m has runs' else if (![...recognizerOrder, ...voiceOrder, ...translatorOrder]
          .contains(m)) '$m is not a model of section 3',
  ];
  if (named.isNotEmpty) throw StateError('--unmeasured names a model wrongly: ${named.join(', ')}');
  String runsOf(int n) => '$n ${n == 1 ? 'run' : 'runs'}';
  final missing = [
    if (rec.isNotEmpty)
      for (final m in recognizerOrder)
        if ((rec[m]?.length ?? 0) != 2 && !unmeasured.containsKey(m)) '$m (${runsOf(rec[m]?.length ?? 0)})',
    if (voices.isNotEmpty) ...[for (final m in voiceOrder) if (!voices.containsKey(m) && !unmeasured.containsKey(m))
      '$m (no run)'],
    if (figureDiffs.isNotEmpty) ...[for (final m in translatorOrder)
      if (!figureDiffs.containsKey(m) && !unmeasured.containsKey(m)) '$m (no run)'],
  ];
  if (missing.isNotEmpty) {
    throw StateError('each recognizer is heard in two runs and every other model of section 3 is measured; '
        'not so: ${missing.join(', ')}');
  }
  final recognizer = chooseRecognizer(rec), voice = chooseVoice(voices);
  Map<String, String> notMeasured(List<String> order) =>
      {for (final m in order) if (unmeasured[m] case final why?) m: 'not measured: $why'};
  const none = 'no run of this stage';
  return {
    'recognizer': rec.isEmpty ? none : {
      'verdicts': {...recognizer.verdicts, ...notMeasured(recognizerOrder)},
      'ranking': recognizer.ranking,
    },
    'voice': voices.isEmpty ? none : {
      'verdicts': {...voice.verdicts, ...notMeasured(voiceOrder)},
      'ranking': voice.ranking,
    },
    'translator': figureDiffs.isEmpty ? none : {
      'figure_differences': figureDiffs,
      'mistranslated_votes': votes,
      'not_measured': ?(notMeasured(translatorOrder).isEmpty ? null : notMeasured(translatorOrder)),
      'ranking': votes.length < figureDiffs.length ? 'waits for the vote' : chooseTranslator(votes, figureDiffs),
    },
  };
}

/// The models [values] name as unmeasured (`MODEL=REASON` each), model to reason. Throws [FormatException] for a
/// value without a model and a reason.
Map<String, String> unmeasuredOf(Iterable<String> values) {
  final out = <String, String>{};
  for (final v in values) {
    final m = RegExp(r'^([^=\s]+)=(.+)$').firstMatch(v.trim());
    if (m == null) throw FormatException('--unmeasured takes MODEL=REASON, not "$v"');
    out[m[1]!] = m[2]!.trim();
  }
  return out;
}
