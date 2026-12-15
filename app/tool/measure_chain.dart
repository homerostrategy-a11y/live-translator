/// P1b-5 (8 Dec 2026): a chain's runs against the speed gate (PLAN-DETAIL, "Speed gate"). Each folder of `--runs DIR`
/// holds one run of the chosen set as one chain (`tool/replay.dart` with all three stages live, `--wire`), and the
/// round trips taken before and after it (`round_trip_before.txt`, `round_trip_after.txt`, `tool/round_trip.dart`).
/// Per run, from `measure.dart`'s scores (`scoreCall`, the fixed tools of P1b-5's step 0):
/// - **translated text** (`translation_ms`: from the clip's last voiced sample to the first clause on the card) and
///   **voice start** (`first_audio_mixer_ms`: to its first audio at the mixer), median and p95 by nearest rank over
///   every sentence row (fix round 1, point 5: an earlier row of a turn from its own end): a row without translation
///   or voice, or a turn with no sentence, is over the limit; a row wholly in a pause counts too, from its own end
///   (P1b-5's fix round 2, item E); a row whose measure a stall of the replay held up is
///   counted apart (left out of that median, its turn listed);
/// - **the VPN allowance:** the run's own round trip, the median (nearest rank) of the trips over the open connection
///   before and after it taken together; two of them for the text (recognizer, translator), three for the voice;
/// - **the gate:** median 1.0 s and p95 1.8 s for the text, 1.6 s and 2.5 s for the voice, each plus its allowance;
///   inside only when all four are within;
/// - each turn's final text with the wall clock of the final, and the recognizer's server lag from the wire log.
///
/// From `app/`: `dart tool/measure_chain.dart --manifest ALL36.json --runs DIR [--out CHAIN.json]`. Reads files only.
library;

import 'dart:convert';
import 'dart:io';

import 'package:live_translator_2/store/journal.dart';

import 'measure.dart' show journalsOf, scoreCall;
import 'measure_run.dart';
import 'replay_engine.dart' show overLimit, rankSpread;

/// The speed gate in ms (PLAN-DETAIL): (median, p95) of the translated text and of the voice start.
const (int, int) textGate = (1000, 1800), voiceGate = (1600, 2500);

/// The trips of one `tool/round_trip.dart` output that went over the opening request's connection, in ms.
List<int> tripsOf(String output) {
  final open = RegExp(r'^open: \d+ ms, HTTP \d+, local port (\S+)$', multiLine: true).firstMatch(output)?[1];
  return [
    for (final m in RegExp(r'^trip \d+: (\d+) ms, HTTP \d+, local port (\S+)$', multiLine: true).allMatches(output))
      if (open != null && open != 'null' && m[2] == open) int.parse(m[1]!),
  ];
}

/// The run's round trip: the median by nearest rank of [trips] (before and after taken together), or null.
int? roundTripOf(List<int> trips) => rankSpread(trips)?.median;

/// One measure against its gate plus [allowance] ms: its median and p95 (a value [overLimit] or `"over"` is over).
Map<String, Object?> against(Map<String, Object?> spread, (int, int) gate, int allowance) {
  int value(Object? v) => v is int ? v : overLimit;
  final (median, p95) = (gate.$1 + allowance, gate.$2 + allowance);
  final inside = value(spread['median']) <= median && value(spread['p95']) <= p95;
  return {...spread, 'limit_median': median, 'limit_p95': p95, 'inside': inside};
}

/// The gate of one run's scores ([scores], `scoreCall`'s map) with the round trip [rtMs].
Map<String, Object?> gateOf(Map<String, Object?> scores, int rtMs) {
  final text = against(scores['translation_ms'] as Map<String, Object?>, textGate, 2 * rtMs);
  final voice = against(scores['first_audio_mixer_ms'] as Map<String, Object?>, voiceGate, 3 * rtMs);
  return {
    'round_trip_ms': rtMs,
    'allowance_text_ms': 2 * rtMs,
    'allowance_voice_ms': 3 * rtMs,
    'translated_text': text,
    'voice_start': voice,
    'inside': text['inside'] == true && voice['inside'] == true,
  };
}

/// Each turn's final text: its turn, the ms from its true end, and the wall clock of the final (the row's
/// `timestamp`), with the turns a stall held up named.
List<Map<String, Object?>> finalsWithClock(CallRecord call, List<Turn> turns) {
  final (:rows, outside: _) = assign(call.sentences, turns);
  return [
    for (final t in turns)
      {
        'turn': t.n,
        'final_ms': TurnScore(t, rows[t.n]!).finalMs == overLimit ? null : TurnScore(t, rows[t.n]!).finalMs,
        'clock': rows[t.n]!.isEmpty ? null : rows[t.n]!.last['timestamp'],
      },
  ];
}

Future<void> main(List<String> args) async {
  final o = {for (var i = 0; i + 1 < args.length; i += 2) args[i].replaceFirst('--', ''): args[i + 1]};
  if (o['manifest'] == null || o['runs'] == null) {
    stderr.writeln('Usage: dart tool/measure_chain.dart --manifest ALL36.json --runs DIR [--out CHAIN.json]');
    exit(64);
  }
  final turns = turnsOf(File(o['manifest']!));
  final out = <Map<String, Object?>>[];
  for (final j in journalsOf(Directory(o['runs']!))) {
    String? read(String name) {
      final f = File('${j.parent.path}${Platform.pathSeparator}$name');
      return f.existsSync() ? f.readAsStringSync() : null;
    }

    final call = CallRecord.read(j);
    final wire = read('wire.jsonl');
    final scores = scoreCall(call, j, turns, wire: wire == null ? null : const LineSplitter().convert(wire));
    final scoredTurns = (scores['turns'] as List<Object?>).cast<Map<String, Object?>>();
    final before = tripsOf(read('round_trip_before.txt') ?? ''), after = tripsOf(read('round_trip_after.txt') ?? '');
    final rt = roundTripOf([...before, ...after]);
    out.add({
      'run': scores['run'],
      'models': call.start['models'],
      'started_at': call.start['started_at'],
      'duration_ms': call.end?['duration_ms'],
      'round_trip_before': rankSpread(before) == null ? null
          : {'median': rankSpread(before)!.median, 'n': before.length},
      'round_trip_after': rankSpread(after) == null ? null : {'median': rankSpread(after)!.median, 'n': after.length},
      'gate': rt == null ? 'no round trip' : gateOf(scores, rt),
      for (final k in ['sentences', 'rows_outside_clips', 'turns_lost', 'stalls', 'stalled_turns', 'final_text_ms',
        'translator_own_ms', 'first_audio_from_request_ms', 'early_held', 'early_dropped', 'duplicate_finals',
        'language_right', 'unit_errors', 'figures_wrong', 'cost_cny', 'requests', 'wire'])
        k: scores[k],
      'turns': [
        for (final (i, f) in finalsWithClock(call, turns).indexed)
          {...f, 'first_text_ms': scoredTurns[i]['first_text_ms'],
            'stalled': ?scoredTurns[i]['stalled']},
      ],
    });
  }
  const encoder = JsonEncoder.withIndent('  ');
  if (o['out'] != null) File(o['out']!).writeAsStringSync(encoder.convert(out));
  for (final r in out) {
    stdout.writeln(
        encoder.convert({for (final e in r.entries) if (e.key != 'turns' && e.key != 'wire') e.key: e.value}));
  }
}
