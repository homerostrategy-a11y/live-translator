/// The replay's stalls and the measures they held up (fix round 2 of P1b-4, point 7; P1b-5, step 0, point 1): a
/// measure whose own span a stall of the replay overlaps is counted apart. Moved from `measure_run.dart` (P1b-5, fix
/// round 1, to make room).
library;

import 'package:live_translator_2/store/journal.dart';

import 'measure_run.dart';

/// The replay's stalls: each time the stand-in microphone resumed after a gap (`mic` `resumed`), when (call ms), how
/// long and at which sample.
List<({int atMs, int gapMs, int sample})> stallsOf(CallRecord call) => [
      for (final t in call.traces)
        if (t['event'] == 'mic' && t['state'] == 'resumed')
          (atMs: (t['at_ms'] as num).round(), gapMs: (t['gap_ms'] as num).round(),
              sample: (t['sample'] as num).round()),
    ];

/// The span of each measure of row [i] of [s] (call ms), from where it starts to where it ends (fix round 2, point 7;
/// per row since P1b-5's fix round 1, point 5): `final` from the row's end ([TurnScore.endOf]: the turn's true end for
/// its last row) to its final; `translation` from that end to its first clause; `translator_own` from its final to
/// its first clause; `first_audio_mixer` from its end to its first audio at the mixer; `first_audio` from the start of
/// its first voice request to the first audio of the try that gave it. Every request has its span, whatever its
/// outcome (P1b-5, step 0, point 1): each `translate_request` and `voice_request` trace is written at its end and
/// started its `ms` (an ok voice try: its `first_audio_ms`) before. A measure with no value ends where the requests it
/// waited on ended: the translation and the translator's share at the end of the last translation request; the first
/// audio from the request at the end of the last voice request; the mixer's first audio there too, or, with no voice
/// request and no clause, where the translation ended (the voice waits on the translation's first clause), and then
/// the first audio from the request has that span too (fix round 1, point 17).
Map<String, (int, int)> measureSpans(TurnScore s, int i, List<Map<String, Object?>> traces) {
  final row = s.rows[i];
  if (row['speech_end_mono_ms'] is! num) return const {};
  int? at(String f) => row[f] is num ? (row['speech_end_mono_ms'] as num).round() + (row[f] as num).round() : null;
  final endAt = (row['speech_end_mono_ms'] as num).round() - ((row['end_sample'] as int) - s.endOf(i)) ~/ 16;
  final spans = <String, (int, int)>{};
  void put(String k, int? from, int? to) {
    if (from != null && to != null) spans[k] = (from, to);
  }

  // Each request of the row: (start, end, gave audio).
  List<(int, int, bool)> requests(String event) => [
        for (final t in traces)
          if (t['event'] == event && t['id'] == row['id'] && t['at_ms'] is num)
            () {
              final end = (t['at_ms'] as num).round();
              final ok = event == 'voice_request' && t['outcome'] == 'ok';
              return (end - (((ok ? t['first_audio_ms'] : t['ms']) as num?)?.round() ?? 0), end, ok);
            }(),
      ];
  int? lastEnd(List<(int, int, bool)> r) => r.isEmpty ? null : r.map((x) => x.$2).reduce((a, b) => a > b ? a : b);
  final asked = requests('translate_request'), voiced = requests('voice_request');
  final clause = at('first_text_ms') ?? lastEnd(asked);
  put('final', endAt, at('heard_final_ms'));
  put('translation', endAt, clause);
  put('translator_own', at('heard_final_ms'), clause);
  put('first_audio_mixer', endAt,
      at('first_audio_mixer_ms') ?? lastEnd(voiced) ?? (at('first_text_ms') == null ? clause : null));
  final gave = voiced.where((r) => r.$3).firstOrNull;
  final tries = gave == null ? voiced : voiced.where((r) => r.$2 <= gave.$2);
  if (voiced.isEmpty && at('first_text_ms') == null) {
    put('first_audio', endAt, clause); // no voice request: it waited on the translation, as the mixer's first audio
  } else {
    put('first_audio', tries.isEmpty ? null : tries.map((r) => r.$1).reduce((a, b) => a < b ? a : b),
        gave?.$2 ?? lastEnd(voiced));
  }
  return spans;
}

/// The measures of row [i] of [s] whose span a stall overlaps (the microphone silent from `at_ms` less `gap_ms` to
/// `at_ms`).
Set<String> stalledMeasures(TurnScore s, int i, List<({int atMs, int gapMs, int sample})> stalls,
        List<Map<String, Object?>> traces) =>
    {
      if (stalls.isNotEmpty)
        for (final MapEntry(key: m, value: (from, to)) in measureSpans(s, i, traces).entries)
          if (stalls.any((x) => x.atMs - x.gapMs < to && x.atMs > from)) m,
    };
