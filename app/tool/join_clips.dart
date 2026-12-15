/// P1b-5 (8 Dec 2026): the joined manifest of the long replay (README section 6, row P1b-5). The turns of a manifest
/// in order, again from the first when they run out, each followed by the next pause of a short list (taken in turn,
/// each 0 to 120 s), after 1 s of lead, while a whole clip still fits in the length. Each turn of the joined manifest
/// is one place in the joined audio: its own number (`turn`), the turn of the clip it repeats (`clip_turn`) and the
/// sample where it starts (`start_sample`), so that each sentence's place is known. `tool/replay.dart` joins it the
/// same way: `--manifest JOINED --pause-ms` with the same list (`pauses_ms`), without `--length-s`.
///
/// From `app/`: `dart tool/join_clips.dart --manifest ALL36.json --pauses-ms 1000,6000,... --length-s 1200
/// --out JOINED.json`. Reads and writes files only.
library;

import 'dart:convert';
import 'dart:io';

import 'replay_engine.dart' show clipFile, maxPauseMs;

/// The lead before the first clip, as the replay's.
const int leadMs = 1000;

/// The turns of [turns] joined: in order and again from the first, the pause after each from [pausesMs] in turn, while
/// a whole clip still ends within [lengthMs]. Each turn is a copy of its clip's entry with `turn` (1, 2, ...),
/// `clip_turn` (the entry's own `turn`), `start_sample` and `pause_after_ms`; its file as [fileOf] gives it.
List<Map<String, Object?>> joinTurns(List<Map<String, Object?>> turns, List<int> pausesMs, int lengthMs,
    {String Function(String file)? fileOf}) {
  if (turns.isEmpty) throw const FormatException('no turns to join');
  if (pausesMs.isEmpty || pausesMs.any((p) => p < 0 || p > maxPauseMs)) {
    throw FormatException('a pause is 0 to $maxPauseMs ms: $pausesMs');
  }
  final end = lengthMs * 16;
  final out = <Map<String, Object?>>[];
  var at = leadMs * 16;
  for (var n = 0; at + (turns[n % turns.length]['frames'] as int) <= end; n++) {
    final t = turns[n % turns.length];
    final pause = pausesMs[n % pausesMs.length];
    out.add({
      ...t,
      'turn': n + 1,
      'clip_turn': t['turn'],
      'file': fileOf == null ? t['file'] : fileOf(t['file'] as String),
      'start_sample': at,
      'pause_after_ms': pause,
    });
    at += (t['frames'] as int) + pause * 16;
  }
  return out;
}

Future<void> main(List<String> args) async {
  final o = {for (var i = 0; i + 1 < args.length; i += 2) args[i].replaceFirst('--', ''): args[i + 1]};
  if (o['manifest'] == null || o['pauses-ms'] == null || o['length-s'] == null || o['out'] == null) {
    stderr.writeln('Usage: dart tool/join_clips.dart --manifest M.json --pauses-ms A,B,... --length-s S --out J.json');
    exit(64);
  }
  final manifest = File(o['manifest']!);
  final corpus = jsonDecode(manifest.readAsStringSync()) as Map<String, Object?>;
  final turns = (corpus['turns'] as List<Object?>).cast<Map<String, Object?>>();
  final pauses = [for (final p in o['pauses-ms']!.split(',')) int.parse(p.trim())];
  final joined = joinTurns(turns, pauses, int.parse(o['length-s']!) * 1000,
      fileOf: (f) => clipFile(manifest, f).absolute.path.replaceAll(r'\', '/'));
  File(o['out']!).writeAsStringSync(const JsonEncoder.withIndent('  ').convert({
    'joined_from': manifest.uri.pathSegments.last,
    'lead_ms': leadMs,
    'pauses_ms': pauses,
    'length_ms': int.parse(o['length-s']!) * 1000,
    'turns': joined,
  }));
  final last = joined.last;
  final endMs = ((last['start_sample'] as int) + (last['frames'] as int)) ~/ 16 + (last['pause_after_ms'] as int);
  stdout.writeln('${joined.length} turns (${(joined.length / turns.length).toStringAsFixed(2)} passes of '
      '${turns.length}); the audio ends at ${endMs / 1000} s');
}
