/// P1b-4 (7 Dec 2026): the scoring of the measured run. Each folder of `--runs DIR` that holds a replay's journal is
/// one run with one live stage (`tool/replay.dart`); the turns are those of `--manifest` (the 36 clips), joined as the
/// replay joined them (1 s of lead, `--pause-ms` 6000 between clips). For each run it gives the measures of
/// `measure_run.dart` per turn and in all, with the requests of its wire log (`wire.jsonl`, `tool/wire_log.dart`,
/// read by `measure_wire.dart`) when there is one, and the replay's stalls; then the choice by the rule
/// (`measure_choice.dart`), the translator's with the vote's counts of `--votes FILE` (`{"model": mistranslated
/// sentences}`, each key a translator of the runs) once the three have voted. A model the plan lets go unmeasured
/// (PLAN-DETAIL's stop rules: `qwen-audio-3.1` where the keys do not reach it) is named with `--unmeasured
/// MODEL=REASON`, once for each, and its verdict is "not measured: REASON" (P1b-5, step 0, point 2). The scores are
/// written first; a choice that cannot be made is written as such (`not_made`), and the exit is then 65.
///
/// From `app/`: `dart tool/measure.dart --manifest ALL36.json --runs DIR [--out SCORES.json]
/// [--translations TRANSLATIONS.json] [--votes VOTES.json] [--unmeasured MODEL=REASON]...`. Reads files only;
/// calls nothing.
library;

import 'dart:convert';
import 'dart:io';

import 'package:live_translator_2/store/journal.dart';

import 'measure_pick.dart';
import 'measure_run.dart';
import 'measure_stalls.dart';
import 'measure_wire.dart';
import 'replay_engine.dart' show overLimit;

export 'measure_pick.dart';

/// The scores of one run. A turn of [apart] with no row (the long replay's echo drops counted apart, P1b-5's fix
/// round 2, item H) is left out of the speed measures.
Map<String, Object?> scoreCall(CallRecord call, File journal, List<Turn> turns,
    {List<String>? wire, Set<int> apart = const {}}) {
  final (stage, model) = stageOf(call);
  final (:rows, :outside) = assign(call.sentences, turns);
  final scores = [for (final t in turns) TurnScore(t, rows[t.n]!)];
  // A row wholly in a pause counts in the speed measures too, from its own end (P1b-5's fix round 2, item E).
  final loose = [for (final r in call.sentences) if (!rows.values.any((rs) => rs.contains(r))) TurnScore.loose(r)];
  final voices = stage == 'voice' ? voicesOf(scores, journal) : const <VoiceScore>[];
  final firstAudio = voiceFirstAudio(call);
  final stalls = stallsOf(call);
  // Each row's measure a stall overlaps is left out of its own median only (fix round 2, point 7); per turn, listed.
  final stalledRows = {
    for (final s in [...scores, ...loose])
      for (var i = 0; i < s.rows.length; i++)
        if (stalledMeasures(s, i, stalls, call.traces) case final m when m.isNotEmpty) (s, i): m,
  };
  bool held(TurnScore s, int i, String measure) => stalledRows[(s, i)]?.contains(measure) ?? false;
  final stalled = <int, List<String>>{};
  for (final MapEntry(key: (s, _), value: m) in stalledRows.entries) {
    if (!loose.contains(s)) stalled[s.turn.n] = ({...?stalled[s.turn.n], ...m}.toList()..sort());
  }
  // Every sentence row counts (fix round 1, point 5), a turn with no row as one value over the limit.
  Iterable<int?> rowsOf(String measure, int? Function(TurnScore s, int i) f) => [
        for (final s in [...scores, ...loose])
          if (s.rows.isEmpty && !apart.contains(s.turn.n)) overLimit
          else
            for (var i = 0; i < s.rows.length; i++)
              if (!held(s, i, measure)) f(s, i),
      ];
  int count(bool Function(TurnScore s) f, [Iterable<TurnScore>? of]) => (of ?? scores).where(f).length;
  List<int> turnsWhere(bool Function(TurnScore s) f) => [for (final s in scores) if (f(s)) s.turn.n];
  double rate(Iterable<TurnScore> of) {
    final units = of.fold(0, (n, s) => n + s.unitsScript.length);
    return units == 0 ? 0 : double.parse((of.fold(0, (n, s) => n + s.unitErrors) / units).toStringAsFixed(4));
  }

  int? audioOf(TurnScore s, int i) =>
      firstAudio['${s.rows[i]['id']}'] ?? (s.rows[i]['reason'] == 'stopped' ? null : overLimit);
  final figures = scores.where((s) => s.turn.kind == 'figures');
  final drops = <String, int>{};
  for (final t in call.traces.where((t) => t['event'] == 'early_translation')) {
    drops['${t['reason']}'] = (drops['${t['reason']}'] ?? 0) + 1;
  }
  final eos = (call.start['recognizer_end_of_sentence_ms'] as num?)?.round() ?? 400;
  return {
    'run': journal.parent.uri.pathSegments.where((p) => p.isNotEmpty).last,
    'journal': journal.uri.pathSegments.last,
    'stage': stage,
    'model': model,
    'sentences': call.sentences.length,
    'rows_outside_clips': outside,
    'turns_lost': turnsWhere((s) => s.lost),
    'language_right': count((s) => s.languageRight),
    'full_wrong_language': turnsWhere((s) => s.turn.full && !s.languageRight),
    'reply_or_mixed_wrong_language': turnsWhere((s) => !s.turn.full && !s.languageRight),
    'unit_errors': scores.fold<int>(0, (n, s) => n + s.unitErrors),
    'script_units': scores.fold<int>(0, (n, s) => n + s.unitsScript.length),
    'unit_error_rate': rate(scores),
    'unit_error_rate_en': rate(scores.where((s) => s.turn.lang == 'en')),
    'unit_error_rate_zh': rate(scores.where((s) => s.turn.lang == 'zh')),
    'figure_sentences': figures.length,
    'figures_wrong': [for (final s in figures) if (s.figureWrong) s.turn.n],
    // The ranking's wrong figures over every sentence (fix round 2, point 10); the floor's on the figure sentences.
    'figure_errors': scores.fold<int>(0, (n, s) => n + s.figureErrors),
    'stalls': [for (final x in stalls) {'at_ms': x.atMs, 'gap_ms': x.gapMs, 'sample': x.sample}],
    'stalled_turns': stalled.keys.toList()..sort(),
    'final_text_ms': spreadOf(rowsOf('final', (s, i) => s.latency(i, 'heard_final_ms'))),
    'end_offset_ms': spreadOf(scores.where((s) => !held(s, s.rows.length - 1, 'final')).map((s) => s.endOffsetMs)),
    'early_held': count((s) => s.rows.any((r) => r['early_translation'] == true)),
    'early_dropped': drops,
    'sent_to_rehearing': count((s) => s.rows.any((r) => r['off_pair'] == true)),
    'duplicate_finals': call.traces.where((t) => t['event'] == 'duplicate_final').length,
    'translation_ms': spreadOf(rowsOf('translation', (s, i) => s.latency(i, 'first_text_ms'))),
    'translator_own_ms': spreadOf(rowsOf('translator_own', (s, i) => s.translatorOwnMs(i))),
    'translation_figure_differences': [for (final s in scores) if (s.translationFiguresDiffer) s.turn.n],
    'first_audio_from_request_ms': spreadOf(rowsOf('first_audio', audioOf)),
    'first_audio_mixer_ms': spreadOf(rowsOf('first_audio_mixer', (s, i) => s.latency(i, 'first_audio_mixer_ms'))),
    'voice_sentences': voices.length,
    'voiced': voices.where((v) => v.seconds > 0).length,
    'voices_clearing_floor': voices.where((v) => v.clears).length,
    'voices_off_floor': [
      for (final v in voices)
        if (!v.clears)
          {'turn': v.turn, 'seconds': v.seconds, 'needed': v.neededSeconds, 'loud_share': v.loud,
              if (v.broken) 'broken': true,
            if (v.lost) 'lost': true},
    ],
    'requests': requestsPerMinute(call),
    if (wire != null) 'wire': wireSummary(wire, basis: LagBasis.ofTraces(call.traces, eos.clamp(200, 6000) + 200)),
    'cost_cny': call.end?['cost_cny'],
    'turns': [
      for (final s in scores)
        {
          'turn': s.turn.n, 'kind': s.turn.kind, 'lang': s.turn.lang, 'heard': s.heard,
          'rows_lang': [for (final r in s.rows) r['lang']], 'language_right': s.languageRight,
          'unit_errors': s.unitErrors, 'units': s.unitsScript.length, 'figure_errors': s.figureErrors,
          'final_ms': s.finalMs == overLimit ? null : s.finalMs,
          'translated': s.translated, 'first_text_ms': s.rows.firstOrNull?['first_text_ms'],
          'first_audio_ms': s.rows.isEmpty ? null : firstAudio['${s.rows.first['id']}'],
          'stalled': ?stalled[s.turn.n],
          // The turn's own values a stall held up, each on the row it comes from (P1b-5's fix round 2, item D).
          if (stalled[s.turn.n] != null)
            'stalled_values': [
              if (held(s, s.rows.length - 1, 'final')) 'final_ms',
              if (held(s, 0, 'translation')) 'first_text_ms',
              if (held(s, 0, 'first_audio')) 'first_audio_ms',
            ],
          if (stage == 'voice')
            'voice': [
              for (final v in voices.where((v) => v.turn == s.turn.n))
                {'seconds': v.seconds, 'needed': v.neededSeconds, 'loud_share': v.loud, 'clears': v.clears},
            ],
        },
    ],
  };
}

/// The runs' journals: in each folder of [runs], the replay's `session_*.jsonl`.
List<File> journalsOf(Directory runs) => [
      for (final d in runs.listSync().whereType<Directory>().toList()..sort((a, b) => a.path.compareTo(b.path)))
        ...d.listSync().whereType<File>().where((f) =>
            f.uri.pathSegments.last.startsWith('session_') && f.path.endsWith('.jsonl')),
    ];

/// Writes the scores of [runs] to [out] (when given) first, then makes the choice and writes it with them: a choice
/// that cannot be made is written as `{"not_made": the reason}` (P1b-5, step 0, point 2). Prints each run's scores
/// and the choice; returns the exit code: 0, or 65 when the choice could not be made.
int writeScores(List<Map<String, Object?>> runs, Map<String, int> votes,
    {Map<String, String> unmeasured = const {}, File? out}) {
  const encoder = JsonEncoder.withIndent('  ');
  out?.writeAsStringSync(encoder.convert({'runs': runs}));
  Map<String, Object?> choice;
  var code = 0;
  try {
    choice = choiceOf(runs, votes, unmeasured: unmeasured);
  } on StateError catch (e) {
    stderr.writeln(e.message);
    (choice, code) = ({'not_made': e.message}, 65);
  }
  out?.writeAsStringSync(encoder.convert({'runs': runs, 'choice': choice}));
  for (final r in runs) {
    stdout.writeln(encoder.convert({for (final e in r.entries) if (e.key != 'turns') e.key: e.value}));
  }
  stdout.writeln(encoder.convert(choice));
  return code;
}

Future<void> main(List<String> args) async {
  final o = {for (var i = 0; i + 1 < args.length; i += 2) args[i].replaceFirst('--', ''): args[i + 1]};
  final Map<String, String> unmeasured;
  try {
    unmeasured =
        unmeasuredOf([for (var i = 0; i + 1 < args.length; i += 2) if (args[i] == '--unmeasured') args[i + 1]]);
  } on FormatException catch (e) {
    stderr.writeln(e.message);
    exit(64);
  }
  if (o['manifest'] == null || o['runs'] == null) {
    stderr.writeln('Usage: dart tool/measure.dart --manifest ALL36.json --runs DIR [--out F] [--translations F] '
        '[--votes F] [--unmeasured MODEL=REASON]...');
    exit(64);
  }
  final turns = turnsOf(File(o['manifest']!), pauseMs: int.parse(o['pause-ms'] ?? '6000'));
  final runs = <Map<String, Object?>>[];
  for (final j in journalsOf(Directory(o['runs']!))) {
    final wire = File(joinDir(j.parent, 'wire.jsonl'));
    runs.add(scoreCall(CallRecord.read(j), j, turns,
        wire: wire.existsSync() ? const LineSplitter().convert(wire.readAsStringSync()) : null));
  }
  final votes = o['votes'] == null
      ? <String, int>{}
      : (jsonDecode(File(o['votes']!).readAsStringSync()) as Map<String, Object?>).cast<String, int>();
  const encoder = JsonEncoder.withIndent('  ');
  if (o['translations'] != null) {
    File(o['translations']!).writeAsStringSync(encoder.convert([
      for (final r in runs.where((r) => r['stage'] == 'translator'))
        for (final (i, t) in (r['turns'] as List<Object?>).cast<Map<String, Object?>>().indexed)
          {'translator': r['model'], 'turn': t['turn'], 'kind': t['kind'], 'source_language': turns[i].lang,
            'source': turns[i].source, 'reference': turns[i].reference, 'translation': t['translated']},
    ]));
  }
  exit(writeScores(runs, votes, unmeasured: unmeasured, out: o['out'] == null ? null : File(o['out']!)));
}

String joinDir(Directory d, String name) => '${d.path}${Platform.pathSeparator}$name';
