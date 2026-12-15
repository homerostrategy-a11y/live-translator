/// A v2 call's journal, counted for section 7, row by row as its table says. The journal is folded
/// as the app's History folds it (`CallRecord` in `lib/store/journal.dart`). It is not part of the app.
library;

import 'dart:io';

import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/store/journal.dart';

import 'compare_checks.dart';
import 'compare_hearings.dart';
import 'compare_lost.dart';
import 'compare_stats.dart';
import 'compare_table.dart';
import 'replay_engine.dart' show latencyOf;

/// The other hearings of one v2 call: the journals of its silent replays, `tool/rehear.dart`'s second hearings, the
/// script that was read, and the echo drops in the last second of the window that the check found to be a person
/// or the app's own voice (their start samples).
class V2Inputs {
  const V2Inputs(
      {this.replays = const [], this.rehear, this.script, this.echoPeople = const {}, this.echoOwn = const {}});

  final List<File> replays;
  final File? rehear;
  final File? script;
  final Set<EchoName> echoPeople, echoOwn;
}

/// A green mark is one the app showed: the row's `figures` says so with `mark: green` (the field P3b-2 writes). A
/// journal of a build without the mark has none; nothing is inferred from the verdict.
bool isGreen(Object? figures) => figures is Map<String, Object?> && figures['mark'] == 'green';

/// A sentence without voice: its last state is text only or not translated, or its voice broke; not one Stop cut.
bool withoutVoice(Row s) =>
    s['reason'] != 'stopped' &&
    (s['state'] == 'text_only' || s['state'] == 'not_translated' || s['voice_broken'] == true);

/// One v2 call as section 7 counts it; [needHearing] gets the places that need a second hearing.
CallTable readV2(File file, {V2Inputs inputs = const V2Inputs(), List<Map<String, Object?>>? needHearing}) {
  final call = CallRecord.read(file);
  final t = CallTable('v2', call.id);
  final sentences = call.sentences;
  final saved = utterancesOf(sentences);
  Utterance uttOf(Row s) => saved.firstWhere((u) => u.sentences.contains(s));
  t.saved = saved.length;
  String ids(Iterable<Row> ss) => ss.map((s) => s['id']).join(', ');

  t.durationMs = (call.end?['duration_ms'] as num?)?.toInt() ?? _lastRowMs(call);

  // Duplicate cards: sentences whose samples overlap; each later-saved one marks its utterance.
  final root = List<int>.generate(sentences.length, (i) => i);
  int find(int i) => root[i] == i ? i : root[i] = find(root[i]);
  for (var i = 0; i < sentences.length; i++) {
    for (var j = 0; j < i; j++) {
      final (s, r) = (sentences[i], sentences[j]);
      if (overlap(startOf(s), endOf(s), startOf(r), endOf(r))) root[find(i)] = find(j);
    }
  }
  final byRoot = <int, List<Row>>{};
  for (var i = 0; i < sentences.length; i++) {
    (byRoot[find(i)] ??= []).add(sentences[i]); // in journal order: the first is the card, the rest are again
  }
  final groups = [for (final g in byRoot.values) if (g.length > 1) g];
  t.events[Fault.duplicate] = {for (final g in groups) for (final s in g.skip(1)) uttOf(s)}.length;
  t.items.addAll([for (final g in groups) 'Duplicate: ${ids(g)}']);

  // Utterances without voice.
  final silent = sentences.where(withoutVoice).toList();
  t.events[Fault.noVoice] = {for (final s in silent) uttOf(s)}.length;
  if (silent.isNotEmpty) t.items.add('Without voice: ${ids(silent)}');

  // Restarts without a network drop: an open, after the first, that follows no closed or failed row.
  var (opened, dropped, restarts) = (false, false, 0);
  for (final r in call.traces.where((r) => r['event'] == 'connection')) {
    if (r['state'] == 'closed' || r['state'] == 'failed') dropped = true;
    if (r['state'] != 'open') continue;
    if (opened && !dropped) {
      restarts++;
      t.items.add('Restart: at ${r['at_ms']} ms');
    }
    (opened, dropped) = (true, false);
  }
  t.events[Fault.restart] = restarts;

  final replays = [for (final f in inputs.replays) CallRecord.read(f)];
  checkReplays(call, replays);
  final rehear = inputs.rehear;
  final second = rehear == null
      ? <String, SecondHearing>{}
      : readSecondHearings(rehear, journal: file, recording: call.start['recording']);
  void ask(String id, int start, int end) => needHearing?.add({'id': id, 'start_sample': start, 'end_sample': end});
  _hearings(t, call, uttOf, replays, second, given: replays.isNotEmpty || rehear != null, ask: ask);
  countLost(t, call, saved, replays, second, inputs.script, (person: inputs.echoPeople, own: inputs.echoOwn), ask);
  _latency(t, call);

  for (final s in sentences.where((s) => isGreen(s['figures']))) {
    t.greens.add('${s['id']} | ${s['heard_text']} | ${s['translated_text']}');
  }
  final closes = [
    for (final r in call.traces)
      if (r['event'] == 'connection' && r['state'] == 'closed') '${r['reason']}'
      else if (r['event'] == 'connection' && r['state'] == 'failed') 'failed: ${r['reason']}',
  ];
  final cost = call.end?['cost_cny_per_min'];
  final red = sentences.where((s) => switch (s['figures']) {
    {'verdict': 'differ'} => true, _ => false,
  });
  t.also.addAll([
    'Also: sentences ${sentences.length}',
    'Also: voices dropped to the 4 s rule ${sentences.where((s) => s['reason'] == 'backlog').length}',
    'Also: red figure marks ${red.length}',
    ...figuresHeardDifferently(call, replays, second),
    'Also: connection closes ${byReason(closes)}',
    'Also: cost per minute ${cost == null ? 'not available' : '$cost CNY'}',
  ]);
  return t;
}

/// Without a `session_end` (a crash): from the first row with a time to the last one.
int _lastRowMs(CallRecord call) {
  final start = DateTime.tryParse('${call.start['started_at']}');
  var last = 0;
  for (final t in call.traces) {
    if (t['at_ms'] case final num ms when ms > last) last = ms.toInt();
  }
  for (final s in call.sentences) {
    final at = DateTime.tryParse('${s['timestamp']}');
    if (start != null && at != null && at.difference(start).inMilliseconds > last) {
      last = at.difference(start).inMilliseconds;
    }
  }
  return last;
}

/// Latency from v2's own zero, the recognizer's end of the sentence: each sentence counts as `latencyOf` (the replay
/// tool's one rule) says; a sentence that a microphone gap held up is counted apart.
void _latency(CallTable t, CallRecord call) {
  final eos = (call.start['recognizer_end_of_sentence_ms'] as num?)?.toInt() ?? 400;
  final gaps = [
    for (final r in call.traces)
      if (r['event'] == 'mic' && r['state'] == 'resumed' && r['sample'] is num) (r['sample'] as num).toInt(),
  ];
  for (final s in call.sentences) {
    if (gaps.any((g) => g >= startOf(s) && g <= endOf(s) + eos * 16)) {
      t.heldByGap!.add('${s['id']}');
      continue;
    }
    t.text.addAll([?latencyOf(s, 'first_text_ms')]);
    t.voice.addAll([?latencyOf(s, 'first_audio_mixer_ms')]);
  }
}

/// Wrong direction and cards that were not speech: the counts that need other hearings. A count is a number only
/// when every sentence it depends on was settled by section 7's rule (two others agreeing, or a second hearing that
/// did not fail); otherwise it is not available. [given]: a replay or a second hearing was given at all.
void _hearings(CallTable t, CallRecord call, Utterance Function(Row) uttOf, List<CallRecord> replays,
    Map<String, SecondHearing> second, {required bool given, required void Function(String, int, int) ask}) {
  // A sound tag or a text outside the pair, by v2's own language rule: not speech, once, with no other hearing. A row
  // whose re-hearing was kept apart (`reheard_lang`: not moved, a later sentence had been placed) is speech in the
  // re-hearing's language, and is a re-heard row.
  final textOnly = {
    for (final s in call.sentences)
      if (s['reheard_lang'] == null && decideLanguage('${s['heard_text'] ?? ''}').verdict != Verdict.decided) s,
  };
  final wrong = <Row>[], notSpeech = <Row>[...textOnly];
  var (openW, openN) = (0, 0);
  for (final s in call.sentences) {
    final (a, b, id) = (startOf(s), endOf(s), '${s['id']}');
    if (replays.isEmpty) ask(id, a, b); // with no other recognizer the second hearing is the only reference
    if (textOnly.contains(s)) continue;
    final others = [for (final r in replays) heardAt(r, a, b)];
    final mine = langFromCode('${s['reheard_lang'] ?? s['lang']}');
    // Heard in the other language; a hearing of nothing claims no language, and speech that names none cannot say.
    bool? otherLang(Claim c) => !c.speech ? false : (c.lang == null ? null : c.lang != mine);
    // A hearing differs from the call's in any way: another language, or nothing heard.
    bool differs(Claim c) => !c.speech || (c.lang != null && c.lang != mine);
    var w = crossCheck(others, otherLang, second[id], differs: differs);
    if ((s['reheard'] == true || s['reheard_lang'] != null) && w != Outcome.wrong) w = _reheard(second[id], w, mine);
    final n = crossCheck(others, (c) => !c.speech, second[id], differs: differs);
    for (final (o, title, into) in [(w, 'wrong direction', wrong), (n, 'not speech', notSpeech)]) {
      if (o == Outcome.wrong) into.add(s);
      if (o == Outcome.split && given) t.notes.add('Unsettled, $title (the pinned hearings split): $id');
      if (o == Outcome.unheard && given) {
        final why = second[id] == null ? 'no second hearing given' : 'the second hearing names no language';
        t.notes.add('Not settled, $title ($why): $id');
      }
    }
    if (w == Outcome.unheard) openW++;
    if (n == Outcome.unheard) openN++;
    if (replays.isNotEmpty && (w == Outcome.unheard || n == Outcome.unheard)) ask(id, a, b);
  }
  t.events[Fault.wrongDirection] = openW > 0 ? null : {for (final s in wrong) uttOf(s)}.length;
  t.events[Fault.notSpeech] = openN > 0 ? null : {for (final s in notSpeech) uttOf(s)}.length;
  if (wrong.isNotEmpty) t.items.add('Wrong direction: ${wrong.map((s) => s['id']).join(', ')}');
  if (notSpeech.isNotEmpty) t.items.add('Not speech: ${notSpeech.map((s) => s['id']).join(', ')}');
  if (openN > 0) {
    final n = {for (final s in textOnly) uttOf(s)}.length;
    t.notes.add('Cards for a sound that was not speech, from the text alone: $n');
  }
  if (!given) {
    t.notes.add('Not available: no replay and no second hearing were given'
        '${call.start['recording'] == null ? ', and the call has no recording' : ''}.');
    return;
  }
  for (final (n, title) in [(openW, 'Wrong direction'), (openN, 'Cards for a sound that was not speech')]) {
    if (n > 0) t.notes.add('$title: not available: $n sentence${n == 1 ? ' is' : 's are'} not settled.');
  }
}

/// A re-heard sentence (`reheard`, or `reheard_lang` when it was not moved): the tool hears it with both pins, and
/// heard in the other language than its row's own ([mine], English or Mandarin since the decision on the answer) it
/// went the wrong way. Without a second hearing, or with one that names no language, it is not settled; split pins
/// leave it unsettled.
Outcome _reheard(SecondHearing? h, Outcome w, Lang? mine) {
  final c = h?.claim;
  if (h == null || (c != null && c.speech && c.lang == null)) return Outcome.unheard;
  if (c == null) return Outcome.split;
  return c.lang != null && c.lang != mine ? Outcome.wrong : w;
}
