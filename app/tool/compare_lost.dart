/// Section 7's lost speech in a v2 call: the places the replays hear and the call has no row for, the echo drops in
/// the last second of the window that the check by ear found to be a person, and the script of a scripted call.
/// It is not part of the app.
library;

import 'dart:io';

import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/store/journal.dart';

import 'compare_hearings.dart';
import 'compare_table.dart';

/// One place where speech was lost: heard by the replays (or found by the check) where the call kept no sentence.
class LostPlace {
  LostPlace(this.start, this.end, this.lang);

  int start, end;

  /// The place's side; empty when nothing names one (a drop whose text names no language).
  final String lang;

  /// Its name in the hearing list: two places of one replay may start on one sample in two languages.
  String get id => 'gap_$start${lang.isEmpty ? '' : '_$lang'}';
}

/// The call's `ignored` rows with `reason: echo`.
List<Row> echoDrops(CallRecord call) => [
      for (final t in call.traces)
        if (t['event'] == 'ignored' && t['reason'] == 'echo') t,
    ];

/// An echo drop that began at or after the voice had ended: the last second of the window, checked by ear.
bool lateEcho(Row e) =>
    (e['speech_start_mono_ms'] as num? ?? -1) >= (e['voice_end_mono_ms'] as num? ?? double.infinity);

/// The places where some replay heard speech that the call has no `sentence` row and no echo drop for. A place is
/// merged only with places of its own language that it overlaps, across replays or within one; places of different
/// languages are never one. A drop made while the voice was sounding is an echo by rule; one in the last second of
/// the window is listed to check by ear, and counted only when the check found a person ([countLost]).
List<LostPlace> lostPlaces(CallRecord call, List<CallRecord> replays) {
  final echoes = echoDrops(call);
  final heard = <LostPlace>[];
  for (final r in replays) {
    for (final s in r.sentences) {
      final (a, b) = (startOf(s), endOf(s));
      if (call.sentences.any((x) => overlap(a, b, startOf(x), endOf(x)))) continue;
      if (echoes.any((e) => overlap(a, b, startOf(e), endOf(e)))) continue;
      heard.add(LostPlace(a, b, '${s['lang']}'));
    }
  }
  final places = <LostPlace>[];
  for (final h in heard..sort((a, b) => a.start.compareTo(b.start))) {
    final same = places.lastWhere((p) => p.lang == h.lang, orElse: () => h);
    if (identical(same, h) || !overlap(h.start, h.end, same.start, same.end)) {
      places.add(h);
    } else if (h.end > same.end) {
      same.end = h.end;
    }
  }
  return places;
}

/// The saved utterance a lost place lies in: one of its own side that it overlaps, or that lies less than 0.55 s
/// from it. An utterance of the other side never holds it, even when the place overlaps it. A place with no side is
/// held by the utterance whose span (its start to its end, either side) holds it.
Utterance? utteranceAround(LostPlace p, List<Utterance> saved) {
  if (p.lang.isEmpty) return saved.where((u) => u.start <= p.start && p.end <= u.end).firstOrNull;
  for (final u in saved) {
    final gap = p.start >= u.end ? p.start - u.end : (u.start >= p.end ? u.start - p.end : -1);
    if (u.side == p.lang && gap < joinSamples) return u;
  }
  return null;
}

/// Lost places outside every saved utterance, joined into utterances as saved ones are: per side, while the pause
/// from the last place of that side is under 0.55 s, whatever the other side did in between.
int lostUtterances(List<LostPlace> outside) {
  var n = 0;
  final endOf = <String, int>{};
  for (final p in [...outside]..sort((a, b) => a.start.compareTo(b.start))) {
    final end = endOf[p.lang];
    if (end == null || p.start - end >= joinSamples) n++;
    endOf[p.lang] = end != null && end > p.end ? end : p.end;
  }
  return n;
}

/// The words of a text for matching it to the script, each as often as it is said: Latin words, digit runs and
/// single Han characters.
List<String> wordList(String text) =>
    [for (final m in RegExp(r"[A-Za-z']+|[0-9]+|[㐀-䶿一-鿿]").allMatches(text.toLowerCase())) m[0]!];

/// How many of the words of [want] (each as often as it is said) the words of [pools] hold, a saved word holding
/// one; with [take], the held words are taken out of the pools, the first pool first.
int heldBy(List<String> want, List<List<String>> pools, {bool take = false}) {
  final left = take ? pools : [for (final p in pools) [...p]];
  var n = 0;
  for (final w in want) {
    for (final p in left) {
      if (p.remove(w)) {
        n++;
        break;
      }
    }
  }
  return n;
}

/// The sentences of [script] (one per line) that no row holds, as (number, text). A script sentence is held by a
/// row when half or more of its words, counted as often as they are said, are in that row; when the row alone does
/// not hold half, in that row and the next. Rows are looked at from the row the sentence before was found in: a
/// sentence may be split over two rows, and two sentences may share one. The words a match used are taken out of
/// those rows (only out of the row, when it held half alone), so one saved word holds one scripted word only.
List<(int, String)> scriptWithoutRow(List<String> script, List<Row> sentences) {
  final ordered = [...sentences]..sort((a, b) => startOf(a).compareTo(startOf(b)));
  final rows = [for (final s in ordered) wordList('${s['heard_text']}')];
  final missing = <(int, String)>[];
  var from = 0;
  for (final (i, line) in script.indexed) {
    final want = wordList(line);
    if (want.isEmpty) continue;
    List<List<String>>? use;
    for (var k = from; k < rows.length && use == null; k++) {
      final alone = [rows[k]], both = [rows[k], if (k + 1 < rows.length) rows[k + 1]];
      if (heldBy(want, alone) * 2 >= want.length) {
        (use, from) = (alone, k);
      } else if (heldBy(want, both) * 2 >= want.length) {
        (use, from) = (both, k);
      }
    }
    if (use == null) {
      missing.add((i + 1, line.trim()));
    } else {
      heldBy(want, use, take: true);
    }
  }
  return missing;
}

/// The echo drops in the last second of the window that the check by ear found to be a person, and those it found
/// to be the app's own voice (`--echo-person`, `--echo-own`), each by its start sample, or by its start and end
/// sample (`N:END`) where two or more drops start on one sample.
typedef EchoName = (int, int?);
typedef EchoChecks = ({Set<EchoName> person, Set<EchoName> own});

bool _names(EchoName k, Row e) => k.$1 == startOf(e) && (k.$2 == null || k.$2 == endOf(e));
String _label(EchoName k) => k.$2 == null ? '${k.$1}' : '${k.$1}:${k.$2}';

/// Lost speech of one v2 call into [t]. [echo] holds the late echo drops the check by ear has settled; until every
/// late drop is in it, the call's lost speech is not available (the script's count needs no check). [ask] gets the
/// places that need a second hearing.
void countLost(CallTable t, CallRecord call, List<Utterance> saved, List<CallRecord> replays,
    Map<String, SecondHearing> second, File? script, EchoChecks echo, void Function(String, int, int) ask) {
  final late = [for (final e in echoDrops(call)) if (lateEcho(e)) e];
  for (final (option, samples) in [('--echo-person', echo.person), ('--echo-own', echo.own)]) {
    for (final k in samples) {
      final (s, named) = (_label(k), late.where((e) => _names(k, e)).length);
      if (named == 0) throw FormatException('$option $s: no echo drop in the last second of the window is $s');
      if (named > 1) {
        throw FormatException('$option $s: $named echo drops in the last second of the window start at sample '
            '${k.$1}${k.$2 == null ? '' : ' and end at ${k.$2}'}; name one by its start and end sample, ${k.$1}:END');
      }
    }
  }
  bool isPerson(Row e) => echo.person.any((k) => _names(k, e));
  bool isOwn(Row e) => echo.own.any((k) => _names(k, e));
  if (late.where((e) => isPerson(e) && isOwn(e)).firstOrNull case final e?) {
    throw FormatException('--echo-person and --echo-own both name the drop at samples ${startOf(e)} to ${endOf(e)}: '
        'the check found one of the two, not both');
  }
  final unchecked = late.where((e) => !isPerson(e) && !isOwn(e)).length;
  final lost = <LostPlace>[];
  var unsettled = 0;
  for (final p in replays.isEmpty ? <LostPlace>[] : lostPlaces(call, replays)) {
    final o = crossCheck([for (final r in replays) heardAt(r, p.start, p.end)], (c) => c.speech, second[p.id]);
    final at = 'samples ${p.start} to ${p.end}';
    if (o == Outcome.wrong) lost.add(p);
    if (o == Outcome.split) t.notes.add('Unsettled, lost speech (the pinned hearings split): $at');
    if (o == Outcome.unheard) {
      unsettled++;
      t.notes.add('Not settled, lost speech (no second hearing given): $at');
      ask(p.id, p.start, p.end);
    }
  }
  for (final e in late) {
    final (a, b) = (startOf(e), endOf(e));
    final person = isPerson(e);
    final found = person ? 'a person by the check' : (isOwn(e) ? "the app's own voice by the check" : null);
    t.also.add('Echo drop in the last second of the window, ${found ?? 'to check against the recording'}: '
        'samples $a to $b');
    // A text that names no language (digits only: the rule falls back) gives the place no side.
    final d = decideLanguage('${e['heard_text'] ?? ''}');
    if (person) lost.add(LostPlace(a, b, d.reason == 'fallback' ? '' : d.lang?.code ?? ''));
  }
  lost.sort((a, b) => a.start.compareTo(b.start));
  final inside = <Utterance>{}, outside = <LostPlace>[];
  for (final p in lost) {
    final u = utteranceAround(p, saved);
    if (u == null) outside.add(p);
    if (u != null) inside.add(u);
    t.items.add('Lost: samples ${p.start} to ${p.end}, '
        '${u == null ? 'a whole utterance' : 'inside the utterance of ${u.sentences.first['id']}'}');
  }
  if (script != null) {
    final missing = scriptWithoutRow(script.readAsLinesSync(), call.sentences);
    t.lost = missing.length;
    t.events[Fault.lost] = missing.length;
    t.items.addAll([for (final (n, text) in missing) 'No row for script sentence $n: $text']);
    if (lost.isNotEmpty) t.notes.add('Lost speech: the script counts; the lost places above are not added.');
  } else if (replays.isEmpty) {
    t.lost = t.events[Fault.lost] = null;
    t.notes.add(second.isEmpty
        ? 'Lost speech: not available: no replay and no script were given.'
        : 'Lost speech: not available: with no other live recognizer, only the scripted call can find speech between '
            'the sentences.');
  } else if (unsettled > 0 || unchecked > 0) {
    t.lost = t.events[Fault.lost] = null;
    if (unsettled > 0) {
      t.notes.add('Lost speech: not available: $unsettled place${unsettled == 1 ? ' is' : 's are'} not settled.');
    }
    if (unchecked > 0) {
      t.notes.add('Lost speech: not available: $unchecked echo drop${unchecked == 1 ? '' : 's'} in the last second '
          'of the window wait${unchecked == 1 ? 's' : ''} for the check by ear (--echo-person or --echo-own).');
    }
  } else {
    t.lost = lostUtterances(outside);
    t.events[Fault.lost] = t.lost! + inside.length;
  }
}
