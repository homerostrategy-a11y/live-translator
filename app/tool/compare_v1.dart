/// Live Translator 1's journal, counted for section 7. v1 is read, never changed: its rows are
/// folded as v1's own History folds them (`_TurnFold` in v1's `core/transcript_logger.dart`). It
/// is not part of the app.
///
/// What v1's fields measure (v1's `core/session_controller.dart`): `audio_start_ms` is where the
/// provider heard the speech begin, in ms of audio sent on that one connection; each connection
/// has its own clock, which starts at 0 when it opens (start, restart, refresh). And
/// `speech_end_mono_ms` is v1's session stopwatch, started at Start, when the provider's
/// end-of-speech event came, about 0.55 s after the last word plus the event's own lag; it is
/// shared by both connections. `first_text_ms` and `first_audio_mixer_ms` count from that event.
library;

import 'dart:convert';
import 'dart:io';

import 'package:live_translator_2/pipeline/language.dart';

import 'compare_stats.dart';
import 'replay_engine.dart' show overLimit;
import 'compare_table.dart';

/// v1's end-of-speech event comes 0.55 s after the last word: added to its latencies for the
/// common zero (section 6, "One zero for both apps").
const int v1ZeroMs = 550;

/// Two turns whose audio starts within this on one clock stretch are one speech saved twice.
const int v1SameStartMs = 300;

/// Rows of the two connections less than this apart are one moment ("the same second").
const int v1SameMomentMs = 1000;

/// The rows of a v1 journal, in order; a line that does not parse is skipped, as v1's History does.
List<Map<String, Object?>> v1Rows(File file) => [
      for (final line in const LineSplitter().convert(utf8.decode(file.readAsBytesSync(), allowMalformed: true)))
        if (_decode(line) case final Map<String, Object?> row) row,
    ];

Object? _decode(String line) {
  try {
    return line.trim().isEmpty ? null : jsonDecode(line);
  } catch (_) {
    return null;
  }
}

/// The saved turns, in first-seen order, folded as v1's History folds them (`_TurnFold`, then `loadSavedSession`,
/// which leaves out turns marked `simulated`): a `turn_update` with no turn before it becomes the turn, and a turn
/// row that comes after its update replaces it.
List<Map<String, Object?>> foldV1Turns(List<Map<String, Object?>> rows) {
  final turns = <String, Map<String, Object?>>{};
  final removed = <String>{};
  var anon = 0;
  for (final row in rows) {
    final type = '${row['type'] ?? ''}';
    if (type == 'turn_removed' || type == 'dropped_reply') {
      final named = type == 'turn_removed' ? row['id'] ?? row['entry_id'] : row['entry_id'] ?? row['id'];
      final id = '${named ?? ''}'.trim();
      if (id.isNotEmpty && (type == 'turn_removed' || turns.containsKey(id))) {
        removed.add(id);
        turns.remove(id);
      }
      continue;
    }
    if (type.isNotEmpty && type != 'turn' && type != 'turn_update') continue;
    final raw = '${row['id'] ?? ''}'.trim();
    final id = raw.isNotEmpty ? raw : 'row_${++anon}';
    if (removed.contains(id)) continue;
    final old = turns[id];
    if (type == 'turn_update' && old != null) {
      if (row.containsKey('direction') && row.containsKey('timestamp')) {
        turns[id] = {
          ...row,
          if (!row.containsKey('source_lang') && old.containsKey('source_lang')) 'source_lang': old['source_lang'],
          if (!row.containsKey('target_lang') && old.containsKey('target_lang')) 'target_lang': old['target_lang'],
        };
      } else {
        turns[id] = {...old, ...row};
      }
    } else {
      turns[id] = row;
    }
  }
  return [for (final t in turns.values) if (t['simulated'] != true) t];
}

DateTime? _time(Map<String, Object?> row) => DateTime.tryParse('${row['timestamp'] ?? row['started_at'] ?? ''}');
String _clock(Map<String, Object?> row) => '${row['timestamp'] ?? ''}'.split('T').last;
Lang _from(Object? direction) => direction == 'zh_to_en' ? Lang.zh : Lang.en;

/// Rows of the two connections less than [v1SameMomentMs] apart, paired one to one as one moment each: each row
/// with the earliest row of the other connection not yet paired and within the second, whatever rows of its own
/// connection lie between. A row with no such mate is a moment alone. In the order of each moment's first row.
List<List<Map<String, Object?>>> moments(Iterable<Map<String, Object?>> rows) {
  final out = <List<Map<String, Object?>>>[];
  for (final r in rows) {
    final b = _time(r);
    final mate = out.where((m) {
      final a = _time(m.first);
      return m.length == 1 && m.first['direction'] != r['direction'] && a != null && b != null &&
          b.difference(a).inMilliseconds.abs() < v1SameMomentMs;
    }).firstOrNull;
    if (mate != null) {
      mate.add(r);
    } else {
      out.add([r]);
    }
  }
  return out;
}

List<Map<String, Object?>> _opens(List<Map<String, Object?>> rows) =>
    rows.where((r) => r['type'] == 'trace' && r['event'] == 'connection').toList();

/// When the connection of [t]'s direction last opened at or before [t]: the start of its audio clock's stretch.
DateTime? _stretch(List<Map<String, Object?>> opens, Map<String, Object?> t) {
  final at = _time(t);
  DateTime? open;
  for (final c in opens) {
    final ct = _time(c);
    if (c['direction'] == t['direction'] && ct != null && at != null && !ct.isAfter(at)) open = ct;
  }
  return open;
}

/// Groups of turns whose audio starts at one place of one clock stretch: one speech saved more than once.
List<List<Map<String, Object?>>> v1Duplicates(List<Map<String, Object?>> rows, List<Map<String, Object?>> turns) {
  final opens = _opens(rows);
  DateTime? stretch(Map<String, Object?> t) => _stretch(opens, t);
  final group = List<int>.generate(turns.length, (i) => i);
  int root(int i) => group[i] == i ? i : group[i] = root(group[i]);
  for (var i = 0; i < turns.length; i++) {
    for (var j = i + 1; j < turns.length; j++) {
      final (a, b) = (turns[i]['audio_start_ms'], turns[j]['audio_start_ms']);
      final (sa, sb) = (stretch(turns[i]), stretch(turns[j]));
      if (a is! num || b is! num || sa == null || sb == null) continue;
      if (sa.difference(sb).inMilliseconds.abs() >= v1SameMomentMs) continue; // clocks of different stretches
      if ((a - b).abs() <= v1SameStartMs) group[root(j)] = root(i);
    }
  }
  final byRoot = <int, List<Map<String, Object?>>>{};
  for (var i = 0; i < turns.length; i++) {
    (byRoot[root(i)] ??= []).add(turns[i]);
  }
  return [for (final g in byRoot.values) if (g.length > 1) g];
}

/// The opens of one connection alone, after its own first open, in a call that saved turns of both connections.
/// `audio_start_ms` counts the audio sent on one connection, and after a reconnect v1 first sends again the
/// microphone's last frames, up to 6 s (`_replayBufferedMicRing` in v1's `session_controller.dart`), which its
/// journal does not log; the two clocks then differ by an amount nobody can read, so a duplicate across them cannot
/// be seen, even one whose first copy the other connection saved just before the open. Each is one note. The first
/// open of each connection is no reconnect and gives none; when the two first opens lie a second or more apart, the
/// two audio clocks started apart, and one note (before the others) says that a duplicate across them cannot be seen.
List<String> v1BlindRestarts(List<Map<String, Object?>> rows, List<Map<String, Object?>> turns) {
  if ({for (final t in turns) '${t['direction']}'}.length < 2) return const [];
  final opened = <Object?>{}, notes = <String>[], first = <Object?, Map<String, Object?>>{};
  for (final c in _opens(rows).where((c) => _time(c) != null)) {
    first.putIfAbsent(c['direction'], () => c);
  }
  if (first.length == 2 &&
      _time(first.values.first)!.difference(_time(first.values.last)!).inMilliseconds.abs() >= v1SameMomentMs) {
    final (a, b) = (first.values.first, first.values.last);
    notes.add('Duplicates across the two connections cannot be seen on this call: ${a['direction']} first opened at '
        '${_clock(a)} and ${b['direction']} at ${_clock(b)}, so their audio clocks started apart.');
  }
  for (final m in moments(_opens(rows))) {
    final reopen = [for (final c in m) !opened.add(c['direction'])];
    if (m.length == 1 && reopen.single) {
      notes.add('Duplicates across a one-connection restart cannot be seen: ${m.first['direction']} opened alone at '
          "${_clock(m.first)}, and both connections saved turns on audio clocks that then differ by an amount v1's "
          'journal does not hold (the audio it sends again after a reconnect).');
    }
  }
  return notes;
}

/// v1's matched-amount badge, "Amount matched (2 recognizers)", as its History showed it for a saved turn: the
/// state `verifiedSecondAsr` of `factVerificationState` in v1's `core/models.dart`, from the turn's own fields as
/// `loadSavedSession` in v1's `core/transcript_logger.dart` reads them. A second recognizer's check
/// (`second_asr_check`) is there; neither it nor the turn's own check (`number_check`) lists a mismatch
/// (`missing_in_target`, `extra_in_target`; `has_mismatch` alone is not read, as v1 does not read it) or a figure
/// left open (`unresolved`); one of the two found figures (`source_numbers`, `target_numbers`); and the turn is not
/// cut off (`incomplete`), overlapped (`overlap_unconfirmed`), unclear (`source_transcription_unclear`) or truncated
/// (`source_clip_truncated`). v1's `toJson` writes each of these fields, so the journal holds every condition.
bool v1AmountMatched(Map<String, Object?> turn) {
  final (own, second) = (turn['number_check'], turn['second_asr_check']);
  bool some(Object? c, String k) =>
      c is Map<String, Object?> && c[k] is List<Object?> && (c[k] as List<Object?>).isNotEmpty;
  bool open(Object? c) => some(c, 'missing_in_target') || some(c, 'extra_in_target') || some(c, 'unresolved');
  bool figures(Object? c) => some(c, 'source_numbers') || some(c, 'target_numbers');
  const blocks = ['incomplete', 'overlap_unconfirmed', 'source_transcription_unclear', 'source_clip_truncated'];
  return second is Map<String, Object?> &&
      !open(second) &&
      !open(own) &&
      (figures(second) || figures(own)) &&
      !blocks.any((k) => turn[k] == true);
}

/// One v1 call as section 7 counts it.
CallTable readV1(File file) {
  final rows = v1Rows(file), turns = foldV1Turns(rows);
  final name = file.uri.pathSegments.last.replaceAll(RegExp(r'\.jsonl$'), '');
  final t = CallTable('v1', name)..heldByGap = null;
  final times = [for (final r in rows) ?_time(r)]..sort(); // the latest time minus the earliest, in any row order
  t.durationMs = times.isEmpty ? 0 : times.last.difference(times.first).inMilliseconds;
  t.saved = turns.length;
  String ids(Iterable<Map<String, Object?>> ts) => ts.map((x) => x['id']).join(', ');

  final dups = v1Duplicates(rows, turns);
  t.events[Fault.duplicate] = dups.length;
  t.items.addAll([for (final g in dups) 'Duplicate: ${ids(g)}']);
  t.notes.addAll(v1BlindRestarts(rows, turns));

  final traces = rows.where((r) => r['type'] == 'trace').toList();
  final unanswered = traces.where((r) => r['event'] == 'speech_unanswered').toList();
  final lostMoments = [
    for (final m in moments(unanswered))
      if (m.any((r) => r['provider_reaction'] != null && r['provider_reaction'] != 'none')) m,
  ];
  final drops = rows.where((r) => r['type'] == 'dropped_reply').toList();
  final lostDrops = [
    for (final d in drops)
      // A reply thrown away as a duplicate has its card: its speech is not lost.
      if (d['reason'] != 'language' && d['reason'] != 'duplicate' &&
          decideLanguage('${d['heard_text'] ?? ''}').verdict != Verdict.empty)
        d,
  ];
  t.lost = lostMoments.length + lostDrops.length;
  t.events[Fault.lost] = t.lost;
  t.items
    ..addAll([for (final m in lostMoments) 'Lost: no reply with speech detected at ${_clock(m.first)}'])
    ..addAll([for (final d in lostDrops) 'Lost: reply thrown away (${d['reason']}) at ${_clock(d)}']);

  final wrong = <Map<String, Object?>>[], notSpeech = <Map<String, Object?>>[];
  for (final turn in turns) {
    final from = _from(turn['direction']);
    final d = decideLanguage('${turn['source_text'] ?? ''}', fallback: from);
    if (d.verdict != Verdict.decided) {
      notSpeech.add(turn);
    } else if (d.lang != from && !dups.any((g) => g.contains(turn) && g.any(wrong.contains))) {
      wrong.add(turn); // one hearing saved in both directions is at most one wrong direction
    }
  }
  t.events[Fault.wrongDirection] = wrong.length;
  t.events[Fault.notSpeech] = notSpeech.length;
  if (wrong.isNotEmpty) t.items.add('Wrong direction: ${ids(wrong)}');
  if (notSpeech.isNotEmpty) t.items.add('Not speech: ${ids(notSpeech)}');

  final connections = traces.where((r) => r['event'] == 'connection').toList();
  String reason(Map<String, Object?> r) => '${r['reason'] ?? ''}';
  final restartRows = connections.where((r) => reason(r).startsWith('restart: no reaction to speech')).toList();
  final restarts = moments(restartRows);
  t.events[Fault.restart] = restarts.length;
  t.items.addAll([for (final m in restarts) 'Restart: at ${_clock(m.first)}']);

  final silent = [for (final turn in turns) if (turn['first_audio_mixer_ms'] is! num) turn];
  t.events[Fault.noVoice] = silent.length;
  if (silent.isNotEmpty) t.items.add('Without voice: ${ids(silent)}');

  int onZero(Object? v) => v is num ? v.round() + v1ZeroMs : overLimit; // v1 has no Stop mark
  t.text.addAll([for (final turn in turns) onZero(turn['first_text_ms'])]);
  t.voice.addAll([for (final turn in turns) onZero(turn['first_audio_mixer_ms'])]);

  for (final turn in turns.where(v1AmountMatched)) {
    t.greens.add('${turn['id']} | ${turn['source_text']} | ${turn['translated_text']}');
  }

  t.also.addAll([
    'Also: saved turns ${turns.length}',
    'Also: replies thrown away ${byReason(drops.map((d) => '${d['reason']}'))}',
    'Also: no-reply rows ${unanswered.length}, with speech detected '
        '${unanswered.where((r) => r['provider_reaction'] != null && r['provider_reaction'] != 'none').length}',
    'Also: restart rows ${restartRows.length} (restart: no reaction to speech)',
    'Also: planned refreshes ${connections.where((r) => reason(r).startsWith('refresh')).length} rows',
    'Also: connection closes ${byReason(connections.map(reason).where((r) => r.startsWith('restart: connection')))}',
    'Also: cost per minute not available',
  ]);
  return t;
}
