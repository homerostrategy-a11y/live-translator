/// P1b-5 (8 Dec 2026): the long replay's gate (README section 6, row P1b-5), with the decisions of fix round 1. The
/// turns are those of the joined manifest (`tool/join_clips.dart`), each at its `start_sample`; each sentence row goes
/// to the turn whose clip it overlaps most (`assign`). The checks are in `long_checks.dart`.
/// - **Passed** with 0 duplicate cards, 0 lost sentences, every position right, 0 rows outside the clips (point 8),
///   a `session_end` (point 7), and the joined audio's full length fed: the call's recording holds at least its
///   samples (fix round 2, item F; a call with no recording, or whose recording stopped, is not whole).
/// - **Lost:** a turn with no row, unless its clip has an echo drop that began before the voice it repeats had ended
///   and none that began at or after it (decision 2; fix round 2, item G): such a turn is listed apart with its drops'
///   traces (`echo_drops_apart`) and left out of the spreads (item H). **Duplicate card:** a row whose
///   audio overlaps another row's (the same speech shown twice). The `duplicate_final` traces (a final the app
///   dropped, so no card) are counted apart.
/// - **Position:** each row of a turn against the row of the same rank that the same recognizer gave for the same
///   clip alone (the chain's runs on the 36 clips, `--alone`: isolated utterances on one recognizer connection, 6 s
///   apart, the first clip after 1 s of lead; decision 6), moved by the clip's place: start and end each within 200 ms
///   (3,200 samples, the coordinator's number). A turn heard as another number of rows than alone is right when its
///   first row's start and its last row's end are within 200 ms and its rows do not overlap (decision 3); such turns
///   are listed apart (`split_turns`, with each hearing's rows, item J), their inner boundaries not checked (no
///   reference). Against each run of
///   `--alone` apart; a turn is right when it is within 200 ms in at least one of them.
/// - What only a long call shows, from the journal and the wire log: the recognizer's connections (opens, closes and
///   failures, with the audio replayed) and the positions after a reconnect; each socket's close (code, reason, how
///   long it was idle before it); requests in the busiest minute and error messages; finals out of order and
///   completions repeated for one item; the replay's stalls and the turns they held up; each turn's final text with
///   the wall clock of its final (point 11).
///
/// From `app/`: `dart tool/measure_long.dart --joined JOINED.json --run DIR --alone-manifest ALL36.json --alone DIR,DIR
/// [--out LONG.json]`. Reads files only.
library;

import 'dart:convert';
import 'dart:io';

import 'package:live_translator_2/store/journal.dart';

import 'long_checks.dart';
import 'measure.dart' show scoreCall;
import 'measure_chain.dart' show finalsWithClock;
import 'measure_run.dart';

export 'long_checks.dart';

/// The long replay's report: [call] (its journal [journal], its wire log [wire]) against the [joined] manifest, and
/// the hearings of the clips alone ([alone], the turns of [aloneTurns]).
Map<String, Object?> longReport(Map<String, Object?> joined, CallRecord call, File journal, List<String> wire,
    List<Turn> aloneTurns, List<CallRecord> alone) {
  final (:turns, :clipOf) = joinedTurnsOf(joined);
  final long = relativeRows(call.sentences, turns);
  final aloneRows = [for (final a in alone) relativeRows(a.sentences, aloneTurns)];
  final each = [for (final a in aloneRows) positions(long, clipOf, a)];
  final noRow = {for (final t in turns) if (long[t.n]!.isEmpty) t.n};
  final apart = echoesApart(call, turns, noRow);
  final lost = [for (final n in noRow) if (!apart.any((e) => e['turn'] == n)) n];
  List<String> against(int n) => [for (final p in each) describe(p[n])];
  final wrong = [
    for (final t in turns)
      if (long[t.n]!.isNotEmpty && !positionRight([for (final p in each) p[t.n]]))
        {'turn': t.n, 'clip_turn': clipOf[t.n], 'against': against(t.n)},
  ];
  final split = [
    for (final t in turns)
      if (each.any((p) => p[t.n] != null && p[t.n]!.rows != p[t.n]!.alone))
        {'turn': t.n, 'clip_turn': clipOf[t.n], 'right': positionRight([for (final p in each) p[t.n]]),
          'rows_samples': ['${long[t.n]}'], 'inner_boundaries': 'not checked: no reference', 'against': against(t.n),
          'alone_rows_samples': [for (final a in aloneRows) '${a[clipOf[t.n]] ?? const []}']}, // item J
  ];
  final connections = [for (final t in call.traces) if (t['event'] == 'connection') t];
  final reopened = [for (final c in connections.where((c) => c['state'] == 'open').skip(1)) c['first_sample'] as int];
  final scores = scoreCall(call, journal, turns, wire: wire.isEmpty ? null : wire,
      apart: {for (final e in apart) e['turn'] as int}); // item H: listed apart, not over
  final dup = overlapping(call.sentences);
  final outside = scores['rows_outside_clips'] as int, duration = call.end?['duration_ms'] as num?;
  final recorded = recordedSamples(call, journal), whole = recorded != null && recorded >= joinedLength(joined);
  return {
    'run': journal.parent.uri.pathSegments.where((p) => p.isNotEmpty).last,
    'started_at': call.start['started_at'], 'duration_ms': duration,
    'turns': turns.length, 'sentences': call.sentences.length, 'rows_outside_clips': outside,
    'gate': {'duplicate_cards': dup.length, 'lost': lost.length, 'echo_drops_apart': apart.length,
      'positions_wrong': wrong.length, 'rows_outside_clips': outside, 'session_end': call.end != null,
      'joined_length_ms': joinedLength(joined) / 16, 'joined_length_samples': joinedLength(joined),
      'recording_samples': recorded, 'whole_length': whole,
      'passed': dup.isEmpty && lost.isEmpty && wrong.isEmpty && outside == 0 && call.end != null && whole},
    'duplicate_pairs': ['$dup'], 'lost_turns': lost, 'echo_drops_apart': apart, 'positions_wrong_turns': wrong,
    'split_turns': split,
    'positions_by_alone_run': [for (final p in each) {for (final e in p.entries) '${e.key}': describe(e.value)}],
    'duplicate_finals_dropped': scores['duplicate_finals'],
    'recognizer_connections': connections,
    'turns_after_a_reconnect': [
      for (final s in reopened)
        {'from_sample': s, 'turns': [for (final t in turns) if (t.start >= s) t.n].take(5).toList()},
    ],
    'sockets': socketsOf(wire),
    'error_messages': errorLines(wire).take(20).toList(),
    'repeated_completions': repeatedCompletions(wire),
    for (final k in ['stalls', 'stalled_turns', 'final_text_ms', 'translation_ms', 'first_audio_mixer_ms',
      'early_held', 'early_dropped', 'cost_cny', 'requests', 'wire'])
      k: scores[k],
    'finals': finalsWithClock(call, turns),
  };
}

Future<void> main(List<String> args) async {
  final o = {for (var i = 0; i + 1 < args.length; i += 2) args[i].replaceFirst('--', ''): args[i + 1]};
  if (o['joined'] == null || o['run'] == null || o['alone-manifest'] == null || o['alone'] == null) {
    stderr.writeln('Usage: dart tool/measure_long.dart --joined J.json --run DIR --alone-manifest ALL36.json '
        '--alone DIR,DIR [--out LONG.json]');
    exit(64);
  }
  final joined = jsonDecode(File(o['joined']!).readAsStringSync()) as Map<String, Object?>;
  final journal = journalIn(Directory(o['run']!));
  final call = CallRecord.read(journal);
  if ('${call.start['replay_pauses_ms']}' != '${joined['pauses_ms']}') {
    stderr.writeln(
        'the run joined its clips with ${call.start['replay_pauses_ms']}, the manifest ${joined['pauses_ms']}');
    exit(65);
  }
  final wireFile = File('${journal.parent.path}${Platform.pathSeparator}wire.jsonl');
  final wire = wireFile.existsSync() ? const LineSplitter().convert(wireFile.readAsStringSync()) : <String>[];
  final out = longReport(joined, call, journal, wire, turnsOf(File(o['alone-manifest']!)),
      [for (final d in o['alone']!.split(',')) CallRecord.read(journalIn(Directory(d)))]);
  const encoder = JsonEncoder.withIndent('  ');
  if (o['out'] != null) File(o['out']!).writeAsStringSync(encoder.convert(out));
  stdout.writeln(encoder.convert(
      {for (final e in out.entries) if (e.key != 'positions_by_alone_run' && e.key != 'finals') e.key: e.value}));
}
