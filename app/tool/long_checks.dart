/// P1b-5: the checks of the long replay (`tool/measure_long.dart`), each on the journal's rows or the wire log's lines.
/// Moved from `measure_long.dart` in fix round 1 (to make room); the fixes of that round are named where they are.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:live_translator_2/store/journal.dart';

import 'compare_lost.dart' show echoDrops, lateEcho;
import 'measure_run.dart';
import 'measure_wire.dart' show isErrorMessage;

/// 200 ms in samples at 16 kHz.
const int positionTolerance = 3200;

/// The turns of a joined manifest, each at its own `start_sample`, and the clip each repeats (`clip_turn`).
({List<Turn> turns, Map<int, int> clipOf}) joinedTurnsOf(Map<String, Object?> joined) {
  final turns = <Turn>[], clipOf = <int, int>{};
  for (final t in (joined['turns'] as List<Object?>).cast<Map<String, Object?>>()) {
    final n = t['turn'] as int;
    turns.add(Turn(n, (t['kind'] as String?) ?? 'full', t['source_language'] as String, t['source'] as String,
        t['reference'] as String, t['start_sample'] as int, t['frames'] as int, t['speech_end_frame'] as int));
    clipOf[n] = t['clip_turn'] as int;
  }
  return (turns: turns, clipOf: clipOf);
}

/// The joined audio's full length in samples: the last turn's end and the pause after it (the replay plays it too).
int joinedLength(Map<String, Object?> joined) {
  final last = (joined['turns'] as List<Object?>).cast<Map<String, Object?>>().last;
  return (last['start_sample'] as int) + (last['frames'] as int) + (last['pause_after_ms'] as int) * 16;
}

/// Each turn's rows as (start, end) from the turn's own start, in samples.
Map<int, List<(int, int)>> relativeRows(List<Map<String, Object?>> sentences, List<Turn> turns) {
  final (:rows, outside: _) = assign(sentences, turns);
  final starts = {for (final t in turns) t.n: t.start};
  return {
    for (final MapEntry(key: n, value: rs) in rows.entries)
      n: [for (final r in rs) ((r['start_sample'] as int) - starts[n]!, (r['end_sample'] as int) - starts[n]!)],
  };
}

/// The rows whose audio overlaps another row's: each such pair, by the rows' ids.
List<(String, String)> overlapping(List<Map<String, Object?>> sentences) {
  final rows = [...sentences]..sort((a, b) => (a['start_sample'] as int) - (b['start_sample'] as int));
  return [
    for (var i = 0; i < rows.length; i++)
      for (var k = i + 1; k < rows.length && (rows[k]['start_sample'] as int) < (rows[i]['end_sample'] as int); k++)
        ('${rows[i]['id']}', '${rows[k]['id']}'),
  ];
}

/// A turn's position against one hearing of its clip alone, in samples (fix round 1, point 15: compared in samples,
/// not rounded to ms first): rank by rank, the largest start and the largest end difference of its rows. A turn heard
/// as another number of rows than alone (decision 3) has its outer span compared, its first row's start and its last
/// row's end; its inner boundaries have no reference and are not checked; [overlap]: two of its rows overlap.
typedef Position = ({int start, int end, int rows, int alone, bool overlap});

/// Right: start and end each within 200 ms; a turn of another number of rows only if its rows do not overlap. (That
/// none of its rows is outside the clips is the gate's own count, `rows_outside_clips`, point 8.)
bool isRight(Position p) =>
    p.start <= positionTolerance && p.end <= positionTolerance && (p.rows == p.alone || !p.overlap);

String describe(Position? p) => p == null
    ? 'no hearing alone'
    : '${p.rows == p.alone ? '' : 'outer span (rows: ${p.rows} here, ${p.alone} alone; inner boundaries not checked: '
        'no reference)${p.overlap ? ', rows overlap' : ''}: '}start ${p.start}, end ${p.end} samples '
        '(${p.start / 16}, ${p.end / 16} ms)';

/// The position of a turn's rows [rs] against its clip's rows alone [a], both from their turn's start; null when the
/// clip alone had no row.
Position? positionOf(List<(int, int)> rs, List<(int, int)> a) {
  if (a.isEmpty) return null;
  if (rs.length != a.length) {
    final sorted = [...rs]..sort((x, y) => x.$1 - y.$1);
    final first = sorted.first.$1, last = sorted.map((r) => r.$2).reduce(math.max);
    final aFirst = a.map((r) => r.$1).reduce(math.min), aLast = a.map((r) => r.$2).reduce(math.max);
    final overlap = [for (var i = 1; i < sorted.length; i++) sorted[i].$1 < sorted[i - 1].$2].any((o) => o);
    return (start: (first - aFirst).abs(), end: (last - aLast).abs(), rows: rs.length, alone: a.length,
        overlap: overlap);
  }
  var (start, end) = (0, 0);
  for (var i = 0; i < rs.length; i++) {
    start = math.max(start, (rs[i].$1 - a[i].$1).abs());
    end = math.max(end, (rs[i].$2 - a[i].$2).abs());
  }
  return (start: start, end: end, rows: rs.length, alone: a.length, overlap: false);
}

/// Each turn's position against [alone] (clip turn to its rows from the clip's start).
Map<int, Position?> positions(
        Map<int, List<(int, int)>> long, Map<int, int> clipOf, Map<int, List<(int, int)>> alone) =>
    {
      for (final MapEntry(key: n, value: rs) in long.entries)
        if (rs.isNotEmpty) n: positionOf(rs, alone[clipOf[n]] ?? const []),
    };

/// Whether a turn's position is right against at least one hearing alone.
bool positionRight(List<Position?> against) => against.any((p) => p != null && isRight(p));

/// Decision 2 of fix round 1: the echo drops (`ignored`, reason `echo`) of the turns in [noRow], each to the turn whose
/// clip it overlaps most. A drop that began before the voice it repeats had ended (`speech_start_mono_ms` below
/// `voice_end_mono_ms`, as `compare_lost.dart`'s `lateEcho` reads it) is the echo rule's designed behaviour. A turn is
/// counted apart only when it has such a drop and none that began at or after the voice's end (fix round 2, item G):
/// it is not lost and is listed here with its drops' traces, the voice's first audio at the mixer where the journal
/// gives it (that sentence's `speech_end_mono_ms` plus its `first_audio_mixer_ms`). Otherwise it is not listed: it is
/// lost (a replay has no echo).
List<Map<String, Object?>> echoesApart(CallRecord call, List<Turn> turns, Set<int> noRow) {
  final (:rows, outside: _) = assign(echoDrops(call), turns);
  final byId = {for (final s in call.sentences) '${s['id']}': s};
  return [
    for (final t in turns)
      if (noRow.contains(t.n) && !rows[t.n]!.any(lateEcho))
        for (final e in rows[t.n]!)
          {
            'turn': t.n, 'echo_of': e['echo_of'], 'heard_text': e['heard_text'],
            'speech_start_mono_ms': e['speech_start_mono_ms'],
            'voice_first_audio_mono_ms': switch (byId['${e['echo_of']}']) {
              {'speech_end_mono_ms': final num end, 'first_audio_mixer_ms': final num ms} => (end + ms).round(),
              _ => null,
            },
            'voice_end_mono_ms': e['voice_end_mono_ms'], 'dropped_at_ms': e['at_ms'],
          },
  ];
}

/// The sockets of a wire log: model, when it connected and closed, the close's code and reason, and the ms from its
/// last message either way to the close (how long the line was idle). The first close of a socket stays: a server's
/// close is followed by the client's own when the adapter closes the socket (fix round 1, point 10).
List<Map<String, Object?>> socketsOf(List<String> lines) {
  final s = <String, Map<String, Object?>>{}, last = <String, int>{};
  for (final l in lines.where((l) => l.trim().isNotEmpty)) {
    final row = jsonDecode(l) as Map<String, Object?>;
    final (t, msg) = (row['t_ms'] as int, row['msg'] as String);
    final id = RegExp(r'^(S\d+) ').firstMatch(msg)?[1];
    if (id == null) continue;
    if (RegExp(r'^S\d+ connect /\S*$').hasMatch(msg)) {
      s[id] = {'socket': id, 'model': RegExp(r'model=([^\s&]*)').firstMatch(msg)?[1] ?? '', 'connect_ms': t};
    } else if (msg.startsWith('$id closed: ') || msg.startsWith('$id client closes')) {
      if (s[id]?['closed_ms'] == null) {
        s[id]?.addAll({'closed_ms': t, 'by': msg.startsWith('$id client') ? 'client' : 'server',
          'close': msg.substring(id.length + 1), 'idle_ms': t - (last[id] ?? t)});
      }
      continue;
    } else if (s[id]?['model'] == '') {
      s[id]!['model'] = RegExp(r'"model"\s*:\s*"([^"]+)"').firstMatch(msg)?[1] ?? '';
    }
    last[id] = t;
  }
  return s.values.toList();
}

/// The wire log's lines whose message has an error in it, read from the decoded `msg` (fix round 1, point 14), as
/// `measure_wire.dart`'s counter reads them.
List<String> errorLines(List<String> lines) => [
      for (final l in lines.where((l) => l.trim().isNotEmpty))
        if (isErrorMessage('${(jsonDecode(l) as Map<String, Object?>)['msg']}')) l,
    ];

/// Completions the service repeated for one item on one connection (`qwen3`'s `completed`, by `item_id`).
int repeatedCompletions(List<String> lines) {
  final seen = <String, int>{};
  for (final l in lines.where((l) => l.contains('input_audio_transcription.completed'))) {
    final msg = (jsonDecode(l) as Map<String, Object?>)['msg'] as String;
    final item = RegExp(r'"item_id"\s*:\s*"([^"]+)"').firstMatch(msg)?[1];
    if (item != null) seen['${msg.split(' ').first} $item'] = (seen['${msg.split(' ').first} $item'] ?? 0) + 1;
  }
  return seen.values.where((n) => n > 1).length;
}

/// The samples of the call's recording, the audio the replay fed (`session_start.recording`, the WAV next to
/// [journal]), from its header and its length (fix round 2, item F); null when the call has none, the file is gone or
/// is not a 16 kHz mono 16-bit WAV, or the recording stopped (trace `recording`, `stopped`).
int? recordedSamples(CallRecord call, File journal) {
  final name = call.start['recording'];
  if (name is! String || call.traces.any((t) => t['event'] == 'recording' && t['state'] == 'stopped')) return null;
  final file = File('${journal.parent.path}${Platform.pathSeparator}$name');
  if (!file.existsSync()) return null;
  final raf = file.openSync();
  try {
    final head = raf.readSync(4096), length = raf.lengthSync(), d = ByteData.sublistView(head);
    if (head.length < 12 || String.fromCharCodes(head.sublist(0, 4)) != 'RIFF') return null;
    var rate = 0;
    for (var at = 12; at + 8 <= head.length; at += 8 + d.getUint32(at + 4, Endian.little)) {
      final id = String.fromCharCodes(head.sublist(at, at + 4)), size = d.getUint32(at + 4, Endian.little);
      if (id == 'fmt ' && at + 24 <= head.length && d.getUint16(at + 10, Endian.little) == 1 &&
          d.getUint16(at + 22, Endian.little) == 16) {
        rate = d.getUint32(at + 12, Endian.little);
      }
      if (id != 'data') continue;
      if (rate != 16000) return null;
      final left = length - at - 8; // a size not final (0 or 0xFFFFFFFF) or past the end: to the end, as readWav
      return (size == 0 || size > left ? left : size) ~/ 2;
    }
    return null;
  } finally {
    raf.closeSync();
  }
}

/// The journal of one run folder (as `run_chain.sh` writes it: `session_*.jsonl` and `wire.jsonl` in it).
File journalIn(Directory run) => run.listSync().whereType<File>().singleWhere(
    (f) => f.uri.pathSegments.last.startsWith('session_') && f.path.endsWith('.jsonl'),
    orElse: () => throw FormatException('no session_*.jsonl in ${run.path}'));
