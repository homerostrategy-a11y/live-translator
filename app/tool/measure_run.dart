/// P1b-4: the measures of one run of the measured run (PLAN-DETAIL, "P1b in detail"), from its journal and the
/// manifest of its clips. One stage is live in a run; the others are the replay's stand-ins. Times are in ms:
/// - final text (a recognizer run): from the clip's last voiced sample (the manifest's `speech_end_frame`) to the
///   sentence's final, that is `heard_final_ms` plus the recognizer's end (`end_sample`) less the true end;
/// - translation (a translator run): `first_text_ms` moved from the row's end to the true end, as final text is: from
///   the clip's last voiced sample to the first clause on the card; and the translator's own share, from the final to
///   that clause (`first_text_ms` less `heard_final_ms`, two times on one clock);
/// - first audio (a voice run): from the voice's first request to its first audio: the tries that gave none, each its
///   `ms`, plus the `first_audio_ms` of the one that gave audio; and `first_audio_mixer_ms` moved to the true end too.
/// Every sentence row counts (P1b-5, fix round 1, point 5): a turn's last row from the clip's last voiced sample, an
/// earlier row from its own end as the recognizer placed it (`TurnScore.endOf`), and a row wholly in a pause from its
/// own end too (`TurnScore.loose`, P1b-5's fix round 2, item E). A row with no value counts as over
/// the limit unless Stop cut it (`latencyOf`); a turn with no sentence counts as over the limit too. A row's measure
/// whose own span a stall of the replay overlaps (`mic` `resumed`, `measure_stalls.dart`) is counted apart: it is left
/// out of its own median only (fix round 2, point 7).
library;

import 'dart:convert';
import 'dart:io';

import 'package:live_translator_2/pipeline/figures.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/store/journal.dart';

import 'measure_text.dart';
import 'replay_engine.dart';

/// One turn of the manifest where it lies in the joined recording (1 s of lead, then each clip and the pause).
class Turn {
  Turn(this.n, this.kind, this.lang, this.source, this.reference, this.start, this.frames, this.speechEnd);

  final int n;

  /// `reply`, `mixed` or `figures` from the script; `full` for v1's six, which have none.
  final String kind;
  final String lang, source, reference;
  final int start, frames, speechEnd;

  /// A sentence in one language that is not a short reply: the recognizer's eligibility counts these.
  bool get full => kind != 'reply' && kind != 'mixed';
  int get trueEnd => start + speechEnd;
}

List<Turn> turnsOf(File manifest, {int leadMs = 1000, int pauseMs = 6000}) {
  final turns = <Turn>[];
  var at = leadMs * 16;
  for (final t in (jsonDecode(manifest.readAsStringSync())['turns'] as List<Object?>).cast<Map<String, Object?>>()) {
    turns.add(Turn(t['turn'] as int, (t['kind'] as String?) ?? 'full', t['source_language'] as String,
        t['source'] as String, t['reference'] as String, at, t['frames'] as int, t['speech_end_frame'] as int));
    at += (t['frames'] as int) + pauseMs * 16;
  }
  return turns;
}

/// The run's live stage and model, from `session_start.models` (only live stages have a price).
(String, String) stageOf(CallRecord call) {
  final models = (call.start['models'] as Map<String, Object?>?)?.cast<String, String>() ?? const {};
  for (final s in ['recognizer', 'translator', 'voice']) {
    if (models[s] case final m?) return (s, m);
  }
  return ('none', 'fake');
}

/// Each sentence row to the turn whose clip it overlaps most; a row that overlaps no clip goes to no turn and is
/// counted ([outside]), so a clip it follows stays lost.
({Map<int, List<Map<String, Object?>>> rows, int outside})
    assign(List<Map<String, Object?>> sentences, List<Turn> turns) {
  final rows = {for (final t in turns) t.n: <Map<String, Object?>>[]};
  var outside = 0;
  for (final s in sentences) {
    final (a, b) = (s['start_sample'] as int, s['end_sample'] as int);
    Turn? best;
    var score = -1 << 62;
    for (final t in turns) {
      final overlap = (b < t.start + t.frames ? b : t.start + t.frames) - (a > t.start ? a : t.start);
      if (overlap > score) (best, score) = (t, overlap);
    }
    if (score <= 0) {
      outside++;
    } else {
      rows[best!.n]!.add(s);
    }
  }
  return (rows: rows, outside: outside);
}

/// What one turn gave in a run.
class TurnScore {
  TurnScore(this.turn, this.rows);

  /// A sentence row wholly in a pause, alone (P1b-5, fix round 2, item E): it has no turn, and its measures count from
  /// its own end as the recognizer placed it.
  TurnScore.loose(Map<String, Object?> row)
      : this(Turn(0, 'pause', '${row['lang']}', '', '', row['end_sample'] as int, 0, 0), [row]);

  final Turn turn;
  final List<Map<String, Object?>> rows;
  String get heard => rows.map((r) => '${r['heard_text']}').join(' ');
  String get translated => rows.map((r) => '${r['translated_text'] ?? ''}').join(' ').trim();
  bool get lost => rows.isEmpty;

  /// The right language: every row on the turn's side; a mixed sentence passes in either language of the pair. A row
  /// heard outside the pair (`off_pair`) has the wrong language unless re-hearing gave it one (`reheard`).
  bool get languageRight => rows.isNotEmpty &&
      rows.every((r) =>
          (r['off_pair'] != true || r['reheard'] == true) &&
          (turn.kind == 'mixed' ? (r['lang'] == 'en' || r['lang'] == 'zh') : r['lang'] == turn.lang));
  List<String> get unitsHeard => scoreUnits(heard);
  List<String> get unitsScript => scoreUnits(turn.source);
  int get unitErrors => rows.isEmpty ? unitsScript.length : editDistance(unitsHeard, unitsScript);

  /// A figure the hearing does not carry as the script has it (step 1 of the figure check, script against hearing):
  /// the floor counts the sentences with one.
  bool get figureWrong => rows.isEmpty || checkFigures(turn.source, heard).differ;

  /// The wrong figures, for the ranking: the script's figures the hearing lacks and the hearing's the script lacks;
  /// a lost sentence lacks all its script's.
  int get figureErrors {
    final c = checkFigures(turn.source, rows.isEmpty ? '' : heard);
    return c.missing.length + c.extra.length;
  }

  /// Figures of the translation against the script's (step 1, as the app checks a card).
  bool get translationFiguresDiffer => rows.isEmpty || checkFigures(turn.source, translated).differ;
  int get finalMs => rows.isEmpty
      ? overLimit
      : (rows.last['heard_final_ms'] as int) + ((rows.last['end_sample'] as int) - turn.trueEnd) ~/ 16;
  int? get endOffsetMs => rows.isEmpty ? null : ((rows.last['end_sample'] as int) - turn.trueEnd) ~/ 16;

  /// Where row [i]'s measures count from (P1b-5, fix round 1, point 5): the last row's from the turn's true end, an
  /// earlier row's from its own end as the recognizer placed it (the manifest has no truth inside a clip).
  int endOf(int i) => i == rows.length - 1 ? turn.trueEnd : rows[i]['end_sample'] as int;

  /// [field] of row [i], moved from that row's end to [endOf], as [finalMs].
  int? latency(int i, String field) => switch (latencyOf(rows[i], field)) {
        final int v when v != overLimit => v + ((rows[i]['end_sample'] as int) - endOf(i)) ~/ 16,
        final v => v,
      };
  int? translatorOwnMs(int i) => switch ((rows[i]['first_text_ms'], rows[i]['heard_final_ms'])) {
        (final num t, final num f) => (t - f).round(),
        _ => latencyOf(rows[i], 'first_text_ms'),
      };
}

/// The voice of one sentence: its length against what its text needs, and its share of frames above -50 dBFS.
class VoiceScore {
  VoiceScore(this.turn, this.seconds, this.neededSeconds, this.loud, {this.broken = false, this.lost = false});

  /// A turn of the manifest with no sentence: one sentence the voice did not clear (fix round 2, point 1).
  final bool lost;

  final int turn;
  final double seconds, neededSeconds;
  final double? loud;

  /// Cut off mid-sentence (`voice_broken`).
  final bool broken;

  /// The floor (PLAN-DETAIL, "How P1b chooses", with the coordinator's decision 1 of fix round 1): at least half the
  /// length its text needs and at most twice it plus 0.5 s, half its frames above -50 dBFS, and not cut off.
  bool get clears => !broken &&
      seconds >= neededSeconds / 2 && seconds <= neededSeconds * 2 + 0.5 && loud != null && loud! >= 0.5;
}

/// The voice of each sentence row of [scores], read from the WAV file the journal saved next to [journal]
/// (`voice_wav`), against that row's own translation; and for each turn with no row (lost, or the run ended before
/// it), one sentence not voiced, so every turn of the manifest counts (fix round 2, point 1).
List<VoiceScore> voicesOf(List<TurnScore> scores, File journal) => [
      for (final s in scores)
        if (s.rows.isEmpty)
          VoiceScore(s.turn.n, 0, neededSeconds(s.turn.reference, chinese: s.turn.lang == 'en'), null, lost: true)
        else
          for (final row in s.rows)
            () {
              final path = row['voice_wav'] as String?;
              final wav = path == null ? null : readWav(File(joinPath(journal.parent.path, path)).readAsBytesSync());
              return VoiceScore(s.turn.n, wav == null ? 0 : wav.pcm16.length / 2 / wav.sampleRate,
                  neededSeconds('${row['translated_text'] ?? ''}', chinese: row['lang'] == 'en'),
                  wav == null ? null : loudShare(wav.pcm16, wav.sampleRate), broken: row['voice_broken'] == true);
            }(),
    ];

/// Each sentence's first audio, by sentence id: from its first voice request, the tries that gave no audio (each its
/// `ms`) and then the `first_audio_ms` of the first that gave audio. A sentence with no such try has none.
Map<String, int> voiceFirstAudio(CallRecord call) {
  final waited = <String, int>{}, first = <String, int>{};
  for (final t in call.traces.where((t) => t['event'] == 'voice_request')) {
    final id = t['id'] as String;
    if (first.containsKey(id)) continue;
    if (t['outcome'] == 'ok') {
      first[id] = (waited[id] ?? 0) + (t['first_audio_ms'] as num).round();
    } else {
      waited[id] = (waited[id] ?? 0) + ((t['ms'] as num?)?.round() ?? 0);
    }
  }
  return first;
}

/// The median and p95 of [values] by the comparison tool's nearest rank, `overLimit` shown as "over".
Map<String, Object?> spreadOf(Iterable<int?> values) {
  final s = rankSpread([for (final v in values) ?v]);
  Object? show(int? v) => v == overLimit ? 'over' : v;
  return {'median': show(s?.median), 'p95': show(s?.p95), 'n': values.where((v) => v != null).length};
}

/// Requests a minute over the run: the translator's and the voice's from `session_end.usage`; the recognizer's
/// connections and re-hearing tries from the traces.
Map<String, Object?> requestsPerMinute(CallRecord call) {
  final end = call.end ?? const {}, usage = (end['usage'] as Map<String, Object?>?) ?? const {};
  final minutes = ((end['duration_ms'] as num?) ?? 0) / 60000;
  final opens = call.traces.where((t) => t['event'] == 'connection' && t['state'] == 'open').length;
  final reheard =
      call.traces.where((t) => t['event'] == 'rehear_request').fold(0, (n, t) => n + (t['attempts'] as int));
  double per(num n) => minutes == 0 ? 0 : double.parse((n / minutes).toStringAsFixed(2));
  return {
    'minutes': double.parse(minutes.toStringAsFixed(2)),
    'translator': usage['mt_requests'], 'translator_per_min': per((usage['mt_requests'] as num?) ?? 0),
    'voice': usage['tts_requests'], 'voice_per_min': per((usage['tts_requests'] as num?) ?? 0),
    'recognizer_connections': opens, 'rehear_tries': reheard, 'rehear_per_min': per(reheard),
  };
}
