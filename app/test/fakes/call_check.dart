/// One random call from its seed to after Stop, and the invariants every call must keep
/// (README section 6, P2c). The call runs the real session, the real mixer wrapper and a real
/// recognizer adapter; the room, the service behind the socket, the translator and the voice are
/// scripted by the seed. A call that breaks an invariant gives a [Violation] naming the seed.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:fake_async/fake_async.dart';
import 'package:live_translator_2/audio/mixer.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/turns.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import '../../tool/chain/qwen_asr_realtime.dart';
import 'package:live_translator_2/store/journal.dart';

import '../../tool/fun_asr_realtime.dart';
import '../../tool/qwen_audio_asr_streaming.dart';
import 'call_plan.dart';
import 'fake_audio.dart' show FakeMic;
import 'fake_wire.dart' show FakeSocket;
import 'paired_call.dart';
import 'room.dart';
import 'room_asr.dart';

class Violation {
  const Violation(this.seed, this.invariant, this.detail);

  final int seed;
  final String invariant;
  final String detail;

  @override
  String toString() => 'seed $seed, $invariant: $detail';
}

/// The invariants, by the name a failure gives:
/// - `one-outcome`: each sentence the service finished has exactly one outcome in the journal, in
///   the service's order: a sentence, its bilingual clauses, or a row saying why there is no card.
/// - `twice`: no stretch of the recording is on two cards. `lost`: none is taken for a repeat.
/// - `positions`: a sentence's samples (and the ones given to its re-hearing) are the ones it was
///   spoken in, to within one frame. `speech-end`: so is the time its speech ended.
/// - `person-dropped`: a person's words are never dropped as an echo or as no speech.
/// - `echo-kept`: one of the app's voices heard back whole, alone, makes no card.
/// - `sound-card`: a sound that is not speech makes no card.
/// - `final-state`: every sentence has exactly one final state (a late translation may turn
///   `not_translated` into `text_only`). `cause`: without translation or voice only where the
///   script made its stage fail, its voice fell behind the 4 s rule, the script took the output
///   from under its voice, or Stop cut it. `played`: a sentence marked played had voice on the ear
///   of its translation, and none of that voice went with an output that was closed. `text-only`: a
///   sentence ended text only or played has its translated text, not empty, written no later than its
///   final state. `usage`: the sentences' usage adds up to the call's in `session_end`, but for the
///   recognizer's audio (the call counts the frames and replays it sent, not the silence a commit
///   adds) and for the translator after an early translation that no sentence came after to take.
/// - `stuck`: no sentence is left waiting: its translation or its end comes within 15 s of its
///   final text, and from its translation to its end its ear is never silent for 12 s while it
///   has an output (a voice that stalls is ended after 10 s by its adapter, as the room's is).
/// - `journal-cards`: the journal read back gives the cards the screen showed, each sentence once.
/// - `replay`: speech captured before Stop reaches the service, and a sentence in progress when a
///   connection ends is heard again by the next one, as long as the 60 s of kept audio hold it.
/// - `devices`: the journal has a row for each thing the script did to the microphone and to the
///   output, at the moment the app can know of it, and no other; a capture that ended is opened
///   again when the rule says, and the count of refused pushes is the output's own.
/// - `timers`, `queues`, `stop-grace`: after Stop no timer is left, nothing is queued or in
///   flight, no answer of the translator or the voice is still listened to, and Stop took no
///   longer than its two waits of one grace each.
/// - `error`: nothing threw.
class CallRun {
  CallRun(this.plan);

  final CallPlan plan;
  late final Room room;
  late final RoomAsr asr;
  late final Session session;
  bool finished = false;
  int stopPressedMs = 0;

  /// How long Stop took; -1 when it did not finish.
  int stopTookMs = -1;
  List<String> timersLeft = const [];
  List<String> leftovers = const [];
  final List<String> errors = [];
  final List<Violation> violations = [];

  /// What the call exercised, for the test that the kept seeds cover the plan.
  final Map<String, int> seen = {};
}

/// Stop's two waits, for the sentence being spoken and for the stages in flight, and one step.
const int stopLimitMs = 2 * 1500 + 100;

/// Runs the call of [seed] on fake time and checks it. [change] may alter the drawn plan first.
CallRun runCall(int seed, {bool timerTraces = false, void Function(CallPlan plan)? change}) {
  final plan = CallPlan.draw(seed);
  change?.call(plan);
  return runPlan(plan, timerTraces: timerTraces);
}

/// Runs the call of [plan], drawn from a seed or written by hand, and checks it.
CallRun runPlan(CallPlan plan, {bool timerTraces = false}) {
  final run = CallRun(plan);
  FakeAsync(includeTimerStackTrace: timerTraces).run((async) {
    runZonedGuarded(() => _drive(run, async), (e, st) => run.errors.add('$e ${_where(st)}'));
  });
  _check(run);
  return run;
}

String _where(StackTrace st) =>
    st.toString().split('\n').where((l) => l.contains('live_translator_2') || l.contains('test/')).take(3).join(' < ');

void _drive(CallRun run, FakeAsync async) {
  final plan = run.plan;
  final room = run.room = Room(async, plan);
  final asr = run.asr = RoomAsr(room);
  const endpoint = AlibabaEndpoint('k3y-room-0123456789abcdef');
  final Recognizer recognizer = switch (plan.taskModel) {
    null => QwenAsrRealtime(endpoint, rehearer: room.rehearer, silenceMs: plan.eosMs, open: asr.open),
    'qwen-audio-3.1-asr-flash-streaming' => QwenAudioAsrStreaming(endpoint,
        rehearer: room.rehearer, silenceMs: plan.eosMs, open: asr.open, taskId: () => 'task'),
    _ => FunAsrRealtime(endpoint, rehearer: room.rehearer, silenceMs: plan.eosMs, open: asr.open, taskId: () => 'task'),
  };
  final sink = MixerSink(backend: room.audio, followDefault: true)
    ..open(deviceId: plan.outputDevice, split: EarSplit.zhLeft);
  room.audio.gain = sink.gain;
  final session = run.session = Session(
    clock: room.clock,
    mic: room.mic,
    recognizer: recognizer,
    translator: room.translator,
    voice: room.voice,
    sink: sink,
    journal: room.journal,
    speedups: plan.speedups,
    mode: 'test',
    build: 'test',
    maxLiveTurns: 1 << 30,
  );
  unawaited(session.start());
  async.elapse(Duration(milliseconds: plan.stopAtMs));
  run.stopPressedMs = room.nowMs;
  var done = false;
  unawaited(session.stop().then((_) => done = true, onError: (Object e) {
    run.errors.add('Stop failed: $e');
    done = true;
  }));
  async.flushMicrotasks();
  var took = 0;
  for (; !done && took < 10000; took += 10) {
    async.elapse(const Duration(milliseconds: 10));
  }
  run.stopTookMs = done ? took : -1;
  // The room's own timers end here: what is still pending is the app's.
  room.shutdown();
  run.timersLeft = [
    for (final t in async.pendingTimers)
      '${t.duration.inMilliseconds} ms${t.isPeriodic ? ' periodic' : ''}'
          '${async.includeTimerStackTrace ? ' from ${_where(t.creationStackTrace)}' : ''}',
  ];
  final rows = room.journal.rows;
  run.leftovers = [
    ..._leftovers(session, rows, finished: room.journal.finished,
        queued: room.audio.lanes.any((l) => l.queued > 0)),
    if (asr.conns.any((c) => c.closedMs == null)) 'a socket is open',
    if (room.translator.listened > 0) '${room.translator.listened} translator answers still listened to',
    if (room.voice.listened > 0) '${room.voice.listened} voice answers still listened to',
  ];
  // Anything the call still does now shows as a row after the journal's end, which throws.
  async.elapse(const Duration(seconds: 30));
  run.finished = true;
}

String _short(String text) => text.length <= 48 ? text : '${text.substring(0, 45)}...';

/// The output's rows as the app has to write them, whatever the plan does to the output: it looks
/// every 5 s from Start, says once what it finds wrong, and opens the output again at the first
/// look at which one can be opened. A device that stops while no output plays changes nothing.
List<String> _outputRows(CallPlan plan, int stopMs) {
  final rows = <String>[], faults = [for (final f in plan.outputFaults) if (f.atMs > 0) f];
  final late = plan.outputFaults.where((f) => f.atMs == 0).firstOrNull;
  var open = late == null, stopped = false, moved = false, backAt = late?.awayMs ?? 0, next = 0;
  int? since;
  for (var look = 5000; look <= stopMs; look += 5000) {
    for (; next < faults.length && faults[next].atMs <= look; next++) {
      final f = faults[next];
      if (f.moved) {
        moved = !moved;
      } else if (open && !stopped) {
        (stopped, backAt) = (true, f.atMs + f.awayMs);
      }
    }
    // A chosen device does not follow the system default.
    final fault = !open ? 'closed' : (stopped ? 'stopped' : (moved && plan.outputDevice.isEmpty ? 'moved' : null));
    if (fault == null) continue;
    if (since == null) rows.add('$fault at $look');
    since ??= look;
    (open, stopped) = (look >= backAt, false);
    if (!open) continue;
    rows.add('reopened at $look after ${look - since} ms');
    (since, moved) = (null, false);
  }
  return rows;
}

/// The app's voice of one sentence heard back whole and alone: its requests, each from its first
/// sample to its last, and nothing else.
bool _wholeVoice(Heard h) {
  final turn = h.parts.first.piece.request?.turn;
  if (turn == null || !turn.whole || h.parts.length != turn.requests.length) return false;
  for (var i = 0; i < h.parts.length; i++) {
    if (!identical(h.parts[i].piece.request, turn.requests[i]) || !h.parts[i].whole) return false;
  }
  return true;
}

/// Who spoke in [h], for a failure's text.
String _who(Heard h) => {
      for (final p in h.parts)
        if (p.piece.repeatOf != null)
          'a person repeating a voice ${p.piece.atMs - p.piece.repeatOf!.endMs!} ms after it ended'
        else if (p.piece.kind == PieceKind.echo)
          'the voice heard back'
        else
          p.piece.kind.name,
    }.join(' + ');

/// The parts of [from, to) that none of [intervals] covers.
List<(int, int)> _gaps(int from, int to, Iterable<(int, int)> intervals) {
  final got = [for (final (a, b) in intervals) if (b > from && a < to) (a, b)]..sort((x, y) => x.$1.compareTo(y.$1));
  final gaps = <(int, int)>[];
  var at = from;
  for (final (a, b) in got) {
    if (a > at) gaps.add((at, a));
    at = math.max(at, b);
  }
  if (at < to) gaps.add((at, to));
  return gaps;
}

/// Keep the original row indices for timing. Only adjacent split outcomes inside the same final can join.
List<List<int>> _outcomes(List<Map<String, Object?>> rows, List<Heard> finals, int frame) {
  bool clauseOf(Map<String, Object?> row, Heard h) {
    final start = row['start_sample'], end = row['end_sample'];
    return row['type'] == 'sentence' && row['split_bilingual'] == true &&
        start is int && end is int && start < end && start < h.to && end > h.from &&
        start >= h.from - frame && end <= h.to + frame;
  }

  final groups = <List<int>>[];
  Heard? split;
  for (final (i, row) in rows.indexed) {
    if (row['type'] != 'sentence' &&
        !(row['type'] == 'trace' && (row['event'] == 'ignored' || row['event'] == 'duplicate_final'))) {
      continue;
    }
    if (split != null && clauseOf(row, split)) {
      groups.last.add(i);
      continue;
    }
    final h = groups.length < finals.length ? finals[groups.length] : null;
    split = h != null && clauseOf(row, h) ? h : null;
    groups.add([i]);
  }
  return groups;
}

/// Splitting may trim whitespace at the cuts. All other text must survive in the original order.
bool _matchesSplit(String text, Iterable<Map<String, Object?>> clauses) {
  for (final clause in clauses) {
    final heard = clause['heard_text'];
    if (heard is! String || heard.isEmpty || !text.startsWith(heard)) return false;
    text = text.substring(heard.length).trimLeft();
  }
  return text.isEmpty;
}

void _check(CallRun run) {
  final plan = run.plan;
  void bad(String invariant, String detail) => run.violations.add(Violation(plan.seed, invariant, detail));
  void saw(String what, [int n = 1]) => run.seen[what] = (run.seen[what] ?? 0) + n;
  for (final e in run.errors) {
    bad('error', e);
  }
  if (!run.finished) return;
  final room = run.room, asr = run.asr, session = run.session;
  final rows = room.journal.rows, rowAt = room.journal.atMs;
  final frame = plan.frameMs * 16;

  // Each sentence the service finished and its one outcome, in order. Stop may come before the
  // last ones are taken: those the service sent after Stop was pressed need none.
  final finals = [for (final h in asr.heard) if (h.text.isNotEmpty || h.failed) h];
  final outcomes = _outcomes(rows, finals, frame);
  final must = finals.where((h) => h.atMs < run.stopPressedMs).length;
  if (outcomes.length < must || outcomes.length > finals.length) {
    bad('one-outcome', 'the service finished ${finals.length} sentences ($must before Stop), '
        'the journal has ${outcomes.length} outcomes');
  }
  final splitSource = <String, String>{};
  final rehearOf = <String, ({int atMs, int from, int to, String? answer})>{};
  final rehearings = room.rehearer.calls.toList();
  var covered = 0;
  for (var i = 0; i < math.min(outcomes.length, finals.length); i++) {
    final h = finals[i], group = outcomes[i], row = rows[group.first];
    final kind = row['type'] == 'sentence' ? 'sentence' : (row['event'] == 'ignored' ? '${row['reason']}' : 'repeat');
    final said = '"${_short(h.text)}"';
    final again = h.from < covered - frame;
    covered = math.max(covered, h.to);
    final split = row['split_bilingual'] == true;
    final matches = split
        ? group.length >= 2 && _matchesSplit(h.text, group.map((index) => rows[index]))
        : row['heard_text'] == h.text;
    if (kind != 'repeat' && !h.failed && !matches) {
      final heard = group.map((index) => rows[index]['heard_text']).join(' ');
      bad('one-outcome', 'outcome ${i + 1} is for "${_short(heard)}", the service sent $said');
      break;
    }
    if (kind == 'repeat') {
      saw('finals taken for a repeat');
      if (!again) bad('lost', '$said (${_who(h)}) was taken for a sentence heard before');
      continue;
    }
    if (again && kind == 'sentence') {
      bad('twice', '$said is on a card again: the samples ${h.from}-${h.to} were finished before');
    }
    if (h.failed || kind == 'recognizer_failed') {
      if (!h.failed || kind != 'recognizer_failed') bad('one-outcome', '$said, failed: ${h.failed}, became $kind');
      saw('sentences the recognizer failed on');
      continue;
    }
    if (h.onlyTags) {
      if (kind != 'no_speech') bad('sound-card', 'the sound $said became $kind');
      saw('sounds ignored');
      continue;
    }
    if (kind == 'no_speech') {
      bad('person-dropped', '$said (${_who(h)}) was ignored as no speech');
    } else if (kind == 'echo') {
      saw('echo drops');
      if (h.personWords) bad('person-dropped', '$said was dropped as an echo of ${row['echo_of']}: ${_who(h)}');
    } else if (_wholeVoice(h)) {
      bad('echo-kept', 'the app\'s own voice $said became card ${row['turn_id']}');
    }
    final start = row['start_sample'], end = rows[group.last]['end_sample'];
    if (start is int && end is int && ((start - h.from).abs() > frame || (end - h.to).abs() > frame)) {
      bad('positions', '$said is at $start-$end and was spoken in ${h.from}-${h.to}: '
          'off by ${start - h.from} and ${end - h.to} samples');
    }
    if (kind != 'sentence') continue;
    if (h.parts.any((p) => p.piece.repeatOf != null && p.personWords)) saw('people repeating a voice, kept');
    if (h.personWords && h.anyEcho) saw('a person and the voice heard back in one sentence');
    if (!h.personWords && h.anyEcho) saw('cards made of the voice heard back');
    if (h.parts.map((p) => p.piece).toSet().length > 1) saw('sentences of two speakers');
    for (final (sample, gapMs) in room.mic.breaks) {
      if (sample <= h.from || sample > h.to) continue;
      saw(gapMs >= 500 ? 'sentences with a microphone gap in them or at their end' : 'sentences over a new capture');
    }
    // Only the outer edges come from the recognizer. Adjacent clauses share the exact same cut sample.
    var nextStart = h.from;
    for (final index in group) {
      final part = rows[index], id = '${part['id']}';
      if (split) splitSource[id] = h.text;
      final from = nextStart, to = index == group.last ? h.to : part['end_sample'] as int;
      if (index != group.first && part['start_sample'] != from) {
        bad('positions', '$said split at $from but sentence $id starts at ${part['start_sample']}');
      }
      nextStart = to;
      final endMs = part['speech_end_mono_ms'] as int, trueMs = room.mic.wallOf(to, end: true);
      if ((endMs - trueMs).abs() > plan.frameMs) {
        bad('speech-end', 'sentence $id of $said ended at $trueMs ms of the call, the journal says $endMs');
      }
      if (part['early_translation'] == true) saw('early translations used');
      if (part['off_pair'] != true) continue;
      saw('re-hearings');
      final at = rehearings.indexWhere((c) => c.atMs == rowAt[index]);
      if (at < 0) {
        bad('positions', '$said was not heard again');
        continue;
      }
      final c = rehearOf[id] = rehearings.removeAt(at);
      if ((c.from - from).abs() > frame || (c.to - to).abs() > frame) {
        bad('positions', 'sentence $id of $said was heard again in ${c.from}-${c.to} and was spoken in $from-$to');
      }
    }
  }

  // One final state for each sentence, and a scripted cause where it has no translation or voice.
  final states = <String, List<(String, String?, int)>>{};
  final heardAt = <String, int>{}, translatedAt = <String, int>{}, firstAudioAt = <String, int>{};
  final textRow = <String, int>{}, stateRow = <String, int>{}; // the first row with its text, the last with a state
  for (var i = 0; i < rows.length; i++) {
    final r = rows[i];
    if (r['type'] == 'sentence') heardAt['${r['id']}'] = rowAt[i];
    if (r['translated_text'] != null) translatedAt.putIfAbsent('${r['id']}', () => rowAt[i]);
    if (r['first_audio_mixer_ms'] != null) firstAudioAt['${r['id']}'] = rowAt[i];
    if ('${r['translated_text'] ?? ''}'.trim().isNotEmpty) textRow.putIfAbsent('${r['id']}', () => i);
    if (r['type'] != 'sentence_update' || r['state'] == null) continue;
    (states['${r['id']}'] ??= []).add(('${r['state']}', r['reason']?.toString(), rowAt[i]));
    stateRow['${r['id']}'] = i;
  }
  final record = CallRecord.fold('call', rows.map(jsonEncode));
  for (final s in record.sentences) {
    final id = '${s['id']}', heard = '${s['heard_text']}', list = states[id] ?? const [];
    final late = list.length == 2 &&
        list[0].$1 == 'not_translated' &&
        (list[1].$1, list[1].$2) == ('text_only', 'late_translation');
    if (list.length != 1 && !late) {
      final all = list.map((e) => '${e.$1} ${e.$2}').join(', ');
      bad('final-state', 'sentence $id "${_short(heard)}" has ${list.length} final states: $all');
    }
    if (list.isEmpty) continue;
    final (state, reason, at) = list.last;
    saw(state == 'played' ? 'sentences played' : 'ended $state, $reason');
    final source = splitSource[id] ?? heard;
    final mt = plan.mt[heard] ?? plan.mtKind(source);
    final voice = plan.voice[heard] ?? plan.voice[source] ?? VoiceKind.ok;
    final translation = '${s['translated_text']}', voiceLang = s['lang'] == 'en' ? Lang.zh : Lang.en;
    final voices = [
      for (final r in room.voice.requests)
        if (r.pushedMs > 0 && r.lang == voiceLang && translation.contains(r.text)) r,
    ];
    String? why;
    switch ((state, reason)) {
      case ('played', _):
        final lost = voices.fold<int>(0, (n, r) => n + r.lostMs);
        if (voices.isEmpty) {
          bad('played', 'sentence $id "${_short(heard)}" ended played and none of its voice reached the output');
        } else if (lost > 0) {
          bad('played', 'sentence $id "${_short(heard)}" ended played, and $lost ms of its voice went with an '
              'output that was closed at ${voices.map((r) => r.goneAtMs).nonNulls.first} ms');
        }
      case ('not_translated' || 'text_only', 'stopped'):
        if (at < run.stopPressedMs) why = 'that was ${run.stopPressedMs - at} ms before Stop';
      case ('not_translated', 'translator_timeout' || 'translator_error'):
        const failing = {MtKind.failAll, MtKind.never, MtKind.late, MtKind.breaks};
        if (!failing.contains(mt)) why = 'its translator was ${mt.name}';
      case ('not_translated', 'off_pair'):
        final answer = rehearOf[id]?.answer;
        final answered = answer != null && answer.trim().isNotEmpty;
        if (rehearOf[id] == null || answered) why = 'its re-hearing answered "$answer"';
      case ('text_only', 'late_translation'):
        if (mt != MtKind.late) why = 'its translator was ${mt.name}';
      case ('text_only', 'voice_timeout'):
        // Empty answers to one clause after the other can take longer than the wait for the first
        // audio: then a clause was still being answered when the wait ran out.
        final asked = room.voice.requests.where((r) => r.lang == voiceLang && translation.contains(r.text));
        final open = asked.any((r) => r.atMs <= at && at <= r.atMs + plan.voiceFirstMs);
        if (voice != VoiceKind.silentAll && !(voice == VoiceKind.empty && open)) why = 'its voice was ${voice.name}';
      case ('text_only', 'voice_error'):
        if (voice != VoiceKind.failAll && voice != VoiceKind.empty) why = 'its voice was ${voice.name}';
      case ('text_only', 'backlog'):
        final ms = room.backlogUnplayedMs[id] ?? 0;
        if (ms <= 4000) why = 'its ear held at most $ms ms of unplayed voice';
      case ('text_only', 'voice_wait_timeout'):
        if (at - heardAt[id]! < 3500 || firstAudioAt.containsKey(id)) {
          why = 'its reservation was younger than 3500 ms or had already played';
        }
      case ('text_only', 'output_lost'):
        // The app looks at its ears every 100 ms. A sentence whose translation was still arriving then ends when its
        // translation is written, in the same moment. Only its own voice counts: the output's turn that began with
        // its first audio, not another sentence's voice of the same words.
        final own = voices.where((r) => r.turn?.lane == laneOf(voiceLang) && r.turn?.startMs == firstAudioAt[id]);
        final gone = own.map((r) => r.goneAtMs).nonNulls, text = translatedAt[id];
        if (!gone.any((g) => at >= g && (at - g <= 100 || (text != null && text > g + 100 && at == text)))) {
          why = gone.isEmpty ? 'no output went from under its voice' : 'the output went at ${gone.join(', ')} ms';
        }
      default:
        why = 'no rule allows that';
    }
    if (why != null) bad('cause', 'sentence $id "${_short(heard)}" ended $state ($reason): $why');
    final text = '${s['translated_text'] ?? ''}'.trim();
    if ((state == 'text_only' || state == 'played') && (text.isEmpty || textRow[id]! > stateRow[id]!)) {
      bad('text-only', 'sentence $id "${_short(heard)}" ended $state ($reason) '
          '${text.isEmpty ? 'with no translated text' : 'before its translated text was written'}');
    }
    // No sentence is left waiting: for its translation, or for an ear that could sound and does not.
    final from = heardAt[id] ?? at, translated = translatedAt[id];
    if ((translated ?? at) - from > 15000) {
      bad('stuck', 'sentence $id "${_short(heard)}" waited ${(translated ?? at) - from} ms after its final text');
    }
    final ear = laneOf(voiceLang);
    for (final (lane, a, b) in [...room.silences, (ear, room.quietSince[ear], at)]) {
      final ms = translated == null || lane != ear ? 0 : math.min(b, at) - math.max(a, translated);
      if (ms > 12000) {
        bad('stuck', 'sentence $id "${_short(heard)}" waited $ms ms, from ${math.max(a, translated!)} ms, for an '
            'ear that had an output and gave no sound');
      }
    }
  }

  // The sentences' usage adds up to the call's, which session_end must hold. An early translation dropped after the
  // last sentence was taken by none: then the call alone has the tries and tokens of the requests of the runs that
  // began after that sentence's row, other than a sentence's own, exactly those. Its text may be any sentence's.
  final end = rows.isNotEmpty && rows.last['type'] == 'session_end'
      ? rows.last['usage'] as Map<String, Object?>? : null;
  if (end == null) bad('usage', 'session_end has no usage');
  final lastRow = rows.lastIndexWhere((r) => r['type'] == 'sentence'), lastAt = lastRow < 0 ? 0 : rowAt[lastRow];
  final early = rows.skip(lastRow + 1).any((r) => r['event'] == 'early_translation');
  // A sentence still open then begins a run of its own with the row of its text, re-heard text too, at that moment.
  final ended = {for (final e in states.entries) if (e.value.isNotEmpty && e.value.last.$3 < lastAt) e.key};
  final starts = {
    for (final (i, r) in rows.indexed)
      if ('${r['type']}'.startsWith('sentence') && !ended.contains('${r['id']}')) (rowAt[i], r['heard_text']),
  };
  final spare = <String, num>{'mt_requests': 0, 'mt_input_tokens': 0, 'mt_output_tokens': 0};
  for (final (i, q) in room.translator.requests.indexed) {
    if (!early || q.firstMs <= lastAt || starts.contains((q.firstMs, q.text))) continue;
    final u = room.translator.reported[i];
    spare['mt_requests'] = spare['mt_requests']! + 1;
    spare['mt_input_tokens'] = spare['mt_input_tokens']! + (u?.inputTokens ?? 0);
    spare['mt_output_tokens'] = spare['mt_output_tokens']! + (u?.outputTokens ?? 0);
  }
  for (final k in ['tts_requests', 'tts_chars', 'rehear_audio_ms', ...spare.keys]) {
    final sum = record.sentences.fold<num>(0, (n, s) => n + (((s['usage'] as Map<String, Object?>?)?[k] as num?) ?? 0));
    final total = (end?[k] as num?) ?? 0;
    if (end != null && total - sum != (spare[k] ?? 0)) {
      bad('usage', 'the sentences used $sum $k, session_end says $total'
          '${early ? ', and an early translation after the last sentence ${spare[k] ?? 0}' : ''}');
    }
  }

  final count = _checkCards(session, record, bad);
  saw('sentences', count);
  saw('cards', session.book.turns.length);

  // Speech captured before Stop reaches the service: live, or replayed into the next connection.
  final ready = [for (final c in asr.conns) if (c.readyMs != null && c.readyMs! <= run.stopPressedMs) c];
  final all = [for (final c in asr.conns) ...c.received];
  for (final s in room.stretches) {
    if (!s.piece.isPerson || room.mic.deliveredMs(s.to - 1) > run.stopPressedMs) continue;
    for (final (a, b) in _gaps(s.from, s.to, all)) {
      final at = room.mic.deliveredMs(a);
      final live = ready.any((c) => c.readyMs! < at && (c.closedMs == null || c.closedMs! > at));
      final next = ready.where((c) => c.readyMs! >= at).firstOrNull;
      if (live || (next != null && next.readyMs! - room.mic.wallOf(a) < 60000 - 2 * plan.frameMs)) {
        bad('replay', 'the samples $a-$b of "${_short(s.piece.text)}" (captured at ${room.mic.wallOf(a)} ms) '
            'were never sent');
        break;
      }
    }
  }
  for (final c in asr.conns) {
    final next = ready.where((n) => n.id > c.id).firstOrNull;
    if (next == null) continue;
    for (final (a, b) in c.unfinished) {
      if (next.missing(a, b) == 0 || next.readyMs! - room.mic.wallOf(a) >= 60000 - 2 * plan.frameMs) continue;
      bad('replay', 'connection ${c.id} ended in the sentence at $a-$b, and connection ${next.id} got '
          '${next.received.isEmpty ? 'nothing' : 'the audio from ${next.received.first.$1}'}');
    }
    if (c.unfinished.isNotEmpty) saw('connections lost in a sentence');
    // Speech the service had only begun to hear lies within the 5 s the next connection goes back.
    for (final (a, b) in c.begun) {
      final into = c.received.last.$2 - a;
      if (next.missing(a, b) == 0 || into > 4 * 16000) continue;
      if (next.readyMs! - room.mic.wallOf(a) >= 60000 - 2 * plan.frameMs) continue;
      final got = next.received.isEmpty ? 'nothing' : 'the audio from ${next.received.first.$1}';
      bad('replay', 'connection ${c.id} ended ${into ~/ 16} ms into the speech at $a-$b, before its first word, '
          'and connection ${next.id} got $got');
    }
    if (c.begun.isNotEmpty) saw('connections lost before the first word of a sentence');
  }

  // The devices: a row for each thing the script did to them, when the app can know, and no other.
  final stop = run.stopPressedMs, mic = room.mic;
  final micRows = [for (final r in rows) if (r['event'] == 'mic') r];
  void same(String what, Iterable<String> journal, Iterable<String> script) {
    final a = journal.isEmpty ? 'nothing' : journal.join(', '), b = script.isEmpty ? 'nothing' : script.join(', ');
    if (a != b) bad('devices', '$what: the journal has $a, the script made $b');
  }

  same('what the capture said', [
    for (final r in micRows)
      if (r['report'] != null) '${r['report']} at ${r['at_ms']}',
  ], [
    for (final (at, what) in mic.said)
      if (at <= stop) '$what at $at',
  ]);
  // A capture that is open and silent is a row at the first look, on the second, 2 s or more after its last
  // samples. A look in the very millisecond in which the samples come again may fall either way.
  final stalled = <String>[], either = <String>[];
  final automatic = <int>{}, boundary = <int>{};
  for (final q in mic.quiet) {
    final firstTick = (q.fromMs + 999) ~/ 1000 * 1000;
    final seen = firstTick + 2000, until = q.untilMs ?? stop + 1;
    if (seen <= stop && seen <= until) (seen < until ? stalled : either).add('at $seen after ${seen - q.fromMs} ms');
    for (var t = firstTick + 5000; t <= stop && t <= until; t += 5000) {
      (t == until || t == stop ? boundary : automatic).add(t);
    }
  }
  final recoveries = [for (final r in micRows)
    if (r['state'] == 'reopened' && r['reason'] == 'stalled') r['at_ms'] as int];
  same('automatic capture reopen', recoveries.where((t) => !boundary.contains(t)).map((t) => '$t'),
      automatic.map((t) => '$t'));
  same('a silent microphone', [
    for (final r in micRows)
      if (r['state'] == 'stalled' && !either.contains('at ${r['at_ms']} after ${r['silent_ms']} ms'))
        'at ${r['at_ms']} after ${r['silent_ms']} ms',
  ], stalled);
  // Samples that come 0.5 s or more late are a gap: where the recording goes on, and how long none came. The
  // first samples of a call are a row only when their absence had been noticed.
  final firstMs = mic.delivered == 0 ? 0 : mic.runs.lastWhere((r) => r.$1 == 0).$2 + plan.frameMs;
  final lateStart = micRows.any((r) => r['state'] == 'stalled' && (r['at_ms'] as int) < firstMs);
  same('samples after a gap', [
    for (final r in micRows)
      if (r['state'] == 'resumed') 'sample ${r['sample']} after ${r['gap_ms']} ms',
  ], [
    if (lateStart) 'sample 0 after ${firstMs - plan.frameMs} ms',
    for (final (sample, gapMs) in mic.breaks)
      if (gapMs >= 500 && sample > 0) 'sample $sample after $gapMs ms',
  ]);
  // A capture that ended is opened again at once if it had given audio, and every 5 s after that or otherwise.
  final captures = <String>[], opening = <String>[];
  for (final e in mic.ended) {
    captures.add('${e.error ? 'error' : 'ended'} at ${e.atMs}');
    var t = e.atMs + (e.hadAudio ? 0 : 5000);
    for (var i = 0; i < e.failStarts && t <= stop; i++, t += 5000) {
      if (i == 0) captures.add('reopen_failed at $t (try 1)');
      opening.add('failed at $t');
    }
    if (t > stop) continue;
    captures.add('reopened at $t (try ${e.failStarts + 1})');
    opening.add('opened at $t');
  }
  same('a capture that ended', [
    for (final r in micRows)
      if (r['reason'] != 'stalled' && const ['ended', 'error', 'reopen_failed', 'reopened'].contains(r['state']))
        '${r['state']} at ${r['at_ms']}${r['tries'] == null ? '' : ' (try ${r['tries']})'}',
  ], captures);
  same('tries to open the capture again',
      [for (final (at, opened) in mic.startCalls.skip(1))
        if (!recoveries.contains(at) || !opened) '${opened ? 'opened' : 'failed'} at $at'], opening);
  final outputs = _outputRows(plan, stop);
  same('an output that went', [
    for (final r in rows)
      if (r['event'] == 'output')
        '${r['state']} at ${r['at_ms']}${r['away_ms'] == null ? '' : ' after ${r['away_ms']} ms'}',
  ], outputs);
  final asked = room.audio.asked.toSet();
  if (asked.length != 1 || asked.first != '"${plan.outputDevice}", ears ${EarSplit.zhLeft.nativeMode}') {
    bad('devices', 'the output was asked for as $asked');
  }
  if (rows.last['type'] == 'session_end' && rows.last['refused_pushes'] != room.audio.refused) {
    bad('devices', 'session_end counts ${rows.last['refused_pushes']} refused pushes, the output refused '
        '${room.audio.refused}');
  }

  // After Stop.
  if (run.stopTookMs < 0 || run.stopTookMs > stopLimitMs) {
    bad('stop-grace', run.stopTookMs < 0 ? 'Stop did not finish in 10 s' : 'Stop took ${run.stopTookMs} ms');
  }
  if (run.timersLeft.isNotEmpty) {
    bad('timers', '${run.timersLeft.length} left after Stop: ${run.timersLeft.take(4).join('; ')}');
  }
  if (run.leftovers.isNotEmpty) bad('queues', run.leftovers.join(', '));

  // What the call exercised.
  saw('calls');
  saw('reconnects', math.max(0, ready.length - 1));
  for (final c in ready.skip(1)) {
    final before = asr.heard.where((h) => h.atMs <= c.readyMs!).lastOrNull;
    final quietMs = c.readyMs! - (before == null ? 0 : room.mic.wallOf(before.to, end: true));
    if (quietMs > 61000) saw('reconnects over 60 s after the last sentence');
  }
  if (asr.failedOpens > 0) saw('connections that failed to open', asr.failedOpens);
  saw('sentences cut at 15 s', rows.where((r) => r['event'] == 'commit' && r['reason'] == 'cap').length);
  saw('early translations dropped', rows.where((r) => r['event'] == 'early_translation').length);
  saw('empty finals', asr.heard.where((h) => h.text.isEmpty && !h.failed).length);
  if (plan.stopAtMs < plan.speech.last.atMs + plan.speech.last.ms) saw('Stop before the last words');
  if (run.stopTookMs > 100) saw('Stop waited for a sentence or a stage');
  saw(plan.taskProtocol ? 'calls on the task protocol' : 'calls on the realtime protocol');
  saw('microphone gaps', mic.quiet.length);
  saw('microphone gaps noticed while they lasted', stalled.length);
  if (lateStart) saw('calls whose microphone gave nothing at first');
  final said = [for (final p in plan.speech) if (p.atMs < plan.stopAtMs) p];
  saw('replies of one or two words',
      said.where((p) => p.kind == PieceKind.person && tokensOf(p.text).length <= 2).length);
  saw('pauses of a minute or more', [
    for (var i = 1; i < said.length; i++)
      if (said[i].atMs - said[i - 1].atMs - said[i - 1].ms >= 60000) i,
  ].length);
  saw('captures that ended', mic.ended.length);
  saw('captures that could not be opened again at once',
      mic.ended.where((e) => e.failStarts > 0 || !e.hadAudio).length);
  saw('outputs that went', outputs.where((o) => o.startsWith('stopped')).length);
  saw('calls that began without an output', outputs.where((o) => o.startsWith('closed')).length);
  saw('outputs opened again', outputs.where((o) => o.startsWith('reopened')).length);
  saw('outputs opened again after 5 s or more',
      outputs.where((o) => o.startsWith('reopened') && !o.endsWith(' 0 ms')).length);
  saw('outputs that followed the system default', outputs.where((o) => o.startsWith('moved')).length);
  if (plan.outputDevice.isNotEmpty) saw('calls on a chosen output');
  run.seen.removeWhere((_, n) => n == 0);
}

List<String> _leftovers(Session session, List<Map<String, Object?>> rows,
    {required bool finished, required bool queued}) => [
    if (session.playback.length(Lang.zh) + session.playback.length(Lang.en) > 0) 'sentences wait on an ear',
    if (session.inFlight > 0) '${session.inFlight} sentences or stages in flight',
    if (queued) 'the output holds audio',
    if (session.link.connected) 'the recognizer is connected',
    if (session.status != SessionStatus.stopped) 'the call is ${session.status.name}',
    if (!finished) 'the journal is open',
    if (rows.isEmpty || rows.last['type'] != 'session_end') 'the journal does not end with session_end',
];

int _checkCards(Session session, CallRecord record, void Function(String, String) bad) {
  // The journal read back gives the cards the screen showed, each sentence on one card.
  final fromJournal = <String>[];
  var turnId = '';
  for (final s in record.sentences) {
    final line = '${s['id']} [${s['lang']}] ${s['heard_text']} => ${s['translated_text']} '
        '(${s['state']} ${s['reason']})';
    if (fromJournal.isEmpty || s['turn_id'] != turnId) {
      turnId = '${s['turn_id']}';
      fromJournal.add('$turnId speaker ${s['speaker']}: $line');
    } else {
      fromJournal[fromJournal.length - 1] = '${fromJournal.last} / $line';
    }
  }
  final onScreen = [
    for (final t in session.book.turns)
      '${t.id} speaker ${t.speaker}: ${t.sentences.map((s) => '${s.id} [${s.lang.code}] ${s.heard} => '
          '${s.translation ?? s.arriving} (${s.state.code} ${s.reason})').join(' / ')}',
  ];
  for (var i = 0; i < math.max(fromJournal.length, onScreen.length); i++) {
    final a = i < fromJournal.length ? fromJournal[i] : 'nothing', b = i < onScreen.length ? onScreen[i] : 'nothing';
    if (a == b) continue;
    bad('journal-cards', 'the journal gives "$a", the screen showed "$b"');
    break;
  }
  final ids = [for (final t in session.book.turns) ...t.sentences.map((s) => s.id)];
  if (ids.toSet().length != ids.length) bad('journal-cards', 'a sentence is on two cards: $ids');
  return ids.length;
}

/// A scripted service sends both sockets the same microphone span. Arrival order, language, routing,
/// capture stalls, failed dials and the length of each utterance vary independently of the adapter.
List<Violation> runPairedCall(int seed) => fakeAsync((time) {
  final errors = <Violation>[], random = math.Random(seed);
  void bad(String rule, String detail) => errors.add(Violation(seed, rule, detail));
  final mic = FakeMic();
  final c = PairedCall(time, input: mic), s = c.session;
  final script = <(String, String)>[];
  final filters = [for (var n = 0; n < 3; n++) ...DirectionFilter.values]..shuffle(random);
  final outage = 1 + random.nextInt(6), resume = random.nextInt(filters.length);
  var presses = 0;
  for (final (i, filter) in filters.indexed) {
    c.select(filter);
    final both = filter == DirectionFilter.both;
    final lang = filter.pinnedLang ?? (random.nextBool() ? Lang.en : Lang.zh);
    if (i == outage || random.nextInt(8) == 0) {
      final wire = c.bySource[lang]!;
      c.sockets.failNext = 1 + random.nextInt(2);
      wire.drop();
      c.tick();
      for (var n = 0; !s.link.connected && n < 300; n++) { c.tick(100); }
      if (!s.link.connected || identical(c.bySource[lang], wire)) {
        bad('reconnect', 'turn $i did not get a replacement socket');
        break;
      }
    }
    if (i == resume || random.nextInt(5) == 0) {
      mic.away = true;
      c.tick(3100 + random.nextInt(500));
      if (!s.devices.micSilent) bad('devices', 'turn $i did not notice stalled input');
      final starts = mic.starts;
      s.devices.resume();
      presses++;
      mic.away = false;
      c.tick(300);
      if (mic.starts != starts + 1 || s.devices.micSilent) bad('devices', 'Resume failed at turn $i');
    }
    c.tick(800 + random.nextInt(700));
    if (c.stages.directionSockets.length != (both ? 2 : 1)) bad('routing', 'wrong socket count at turn $i');
    final (input, output) = lang == Lang.en ? ('Platform $i', '站台$i') : ('车票$i', 'Ticket $i');
    script.add((input, output));
    final duration = 300 + random.nextInt(250);
    final sides = [lang, if (both) lang.other]..shuffle(random);
    for (final side in sides) {
      _serveTurn(c.bySource[side]!, '$i', input, side == lang ? output : null, duration);
    }
    c.tick(350 + random.nextInt(350));
  }
  final elapsed = c.stop();
  if (elapsed < 0 || elapsed > stopLimitMs) bad('stop', 'took $elapsed ms');
  final journal = c.journal, rows = journal.rows, record = journal.record;
  if (_checkCards(s, record, bad) != script.length) bad('outcomes', 'expected ${script.length} sentences');
  for (final (i, sentence) in record.sentences.indexed) {
    final actual = (sentence['heard_text'], sentence['translated_text']);
    if (i >= script.length || actual != script[i]) bad('ownership', 'turn $i produced $actual');
    final finals = rows.where((r) => r['type'] == 'sentence_update' && r['id'] == sentence['id'] && r['state'] != null);
    if (finals.length != 1 || !['text_only', 'played'].contains(sentence['state'])) {
      bad('final-state', 'turn $i has ${finals.length} outcomes, last ${sentence['state']}');
    }
  }
  if (s.reconnects == 0 || presses == 0 ||
      journal.traces('mic').where((r) => r['state'] == 'resume_asked').length != presses) {
    bad('coverage', 'missing reconnect or Resume');
  }
  final left = _leftovers(s, rows, finished: journal.finished, queued: [0, 1].any((i) => c.audio.queuedMs(i) > 0));
  if (c.sockets.opened.any((socket) => !socket.closed)) left.add('open socket');
  if (left.isNotEmpty) bad('queues', left.join(', '));
  if (time.pendingTimers.isNotEmpty) bad('timers', '${time.pendingTimers}');
  c.tick(30000); // MemoryJournal refuses every write after finish.
  return errors;
});

void _serveTurn(FakeSocket socket, String id, String input, String? output, int ms) {
  final end = socket.audioBytes ~/ 32;
  void event(String type, Map<String, Object?> fields) => socket.serve({'type': type, 'item_id': id, ...fields});
  event('input_audio_buffer.speech_started', {'audio_start_ms': end - ms});
  event('input_audio_buffer.speech_stopped', {'audio_end_ms': end});
  event('conversation.item.input_audio_transcription.completed', {'transcript': input});
  if (output != null) {
    event('response.text.done', {'text': output});
    event('response.audio.delta', {'delta': base64Encode(List.filled(960, 1))});
  }
  event('response.done', {'response': {'id': 'r$id', 'status': 'completed'}});
}
