// P1b-5, fix round 2 (`reviews/p1b-5-fixes-decision.md`): items D and E, the speed measures and the choice. (Items F
// to H and J, the long replay's checks, are in `chain_fix1_test.dart`, beside its fixture.) Each expected value is the
// decision's case or worked by hand in the comment, never read off the code under test. D's other half, a stall on
// a turn's last row, was added in P2b's first commit (passed on from P1b-5's last check).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/store/journal.dart';

import '../tool/measure.dart';
import '../tool/measure_chain.dart';
import '../tool/measure_run.dart';
import 'fakes/json_map.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('lt2_chain_fix2_'));
  tearDown(() => dir.deleteSync(recursive: true));

  CallRecord callOf(Map<String, String> models, List<Map<String, Object?>> lines) => CallRecord.fold('c', [
        jsonEncode({'type': 'session_start', 'models': models}),
        for (final l in lines) jsonEncode(l),
      ]);
  Map<String, Object?> score(CallRecord call, List<Turn> turns) =>
      scoreCall(call, File(joinPath(dir.path, 'c.jsonl')), turns);
  // One turn of 32,000 frames whose speech ends at 31,520: after the 1 s lead it runs from 16,000 to 48,000, its true
  // end at 47,520, then 6 s of pause to 144,000.
  List<Turn> oneTurn() => turnsOf(File(joinPath(dir.path, 'm.json'))
    ..writeAsStringSync(jsonEncode({
      'turns': [
        {'turn': 6, 'source_language': 'zh', 'source': '在博尔顿见我。', 'reference': 'Meet me in Bolton.',
          'frames': 32000, 'speech_end_frame': 31520},
      ],
    })));
  Map<String, Object?> row(String id, String heard, int start, int end, int monoEnd, int finalMs) => {
        'type': 'sentence', 'id': id, 'heard_text': heard, 'lang': 'zh', 'start_sample': start, 'end_sample': end,
        'heard_final_ms': finalMs, 'speech_end_mono_ms': monoEnd,
      };

  test("D: a turn's value is left out of the choice only when the stall overlapped the row it comes from", () {
    // The decision's case. Turn 6 heard right in two rows: s1 "在博尔顿" from 16,000 to 30,000, its end at 1,000 ms of
    // the call and its final 200 ms later; s2 "见我。" from 30,000 to the true end, at 2,100 ms, its final 400 ms
    // later. A stall silences the microphone from 850 to 1,150 ms: it overlaps s1's final (1,000 to 1,200 ms), not
    // s2's (2,100 to 2,500). The turn's final_ms is its last row's: 400. Two runs of qwen3 so; fun-asr's two runs at
    // 500 ms; qwen-audio-3.1 not measured. Equal on the counts, qwen3's median is 400, 100 ms ahead (past the 50 ms
    // tie): it ranks first. Left out for the first row's stall (before the fix), qwen3 had no time and ranked after.
    final r = score(callOf({'recognizer': 'qwen3-asr-flash-realtime'}, [
      row('s1', '在博尔顿', 16000, 30000, 1000, 200),
      row('s2', '见我。', 30000, 47520, 2100, 400),
      {'type': 'trace', 'event': 'mic', 'at_ms': 1150, 'state': 'resumed', 'gap_ms': 300, 'sample': 18400},
    ]), oneTurn());
    final turn = (r['turns'] as List<Object?>).single as JsonMap;
    expect([r['stalled_turns'], turn['stalled'], turn['final_ms']], [[6], ['final'], 400]);
    final fun = {
      'model': 'fun-asr-realtime', 'stage': 'recognizer', 'full_wrong_language': [],
      'reply_or_mixed_wrong_language': [], 'figures_wrong': [], 'figure_errors': 0, 'unit_errors': 0,
      'script_units': 100, 'figure_sentences': 0, 'turns': [{'turn': 6, 'final_ms': 500}],
    };
    final c = choiceOf([r, r, fun, fun], const {},
        unmeasured: {'qwen-audio-3.1-asr-flash-streaming': 'not run in this test'})['recognizer'] as JsonMap;
    expect((c['verdicts'] as JsonMap)['qwen3-asr-flash-realtime'], 'eligible');
    expect(c['ranking'], ['qwen3-asr-flash-realtime', 'fun-asr-realtime']);
  });

  test("D, its other half: a stall that held up the final of the turn's last row leaves final_ms out of the choice",
      () {
    // Passed on from P1b-5 to P2b's first commit (the three agreed; no test held this). The same turn 6 in the same
    // two rows as D: s1 from 16,000 to 30,000, its end at 1,000 ms of the call, its final 200 ms later; s2 from
    // 30,000 to the true end (47,520), its end at 2,100 ms, its final 400 ms later. The stall now silences the
    // microphone from 2,200 to 2,400 ms (resumed at 2,400 after 200 ms): inside s2's final (2,100 to 2,500), and
    // after s1's (1,000 to 1,200). No row has a translation or a voice, so the final is the only measure with a span.
    // The turn's final_ms is its last row's: 400 + (47,520 - 47,520) / 16 = 400, and that is the value held up, so
    // the turn lists 'final_ms' among its stalled values. Two runs of qwen3 so; fun-asr's two runs at 500 ms;
    // qwen-audio-3.1 not measured. Both are equal on every count (no miss, no figure, no unit error), so time
    // decides. With the flag, qwen3 has no time left in either run: it ranks after the timed fun-asr, which goes
    // first. Without the flag, qwen3's median would be 400, 100 ms ahead of 500 (past the 50 ms tie): first.
    final r = score(callOf({'recognizer': 'qwen3-asr-flash-realtime'}, [
      row('s1', '在博尔顿', 16000, 30000, 1000, 200),
      row('s2', '见我。', 30000, 47520, 2100, 400),
      {'type': 'trace', 'event': 'mic', 'at_ms': 2400, 'state': 'resumed', 'gap_ms': 200, 'sample': 52320},
    ]), oneTurn());
    final fun = {
      'model': 'fun-asr-realtime', 'stage': 'recognizer', 'full_wrong_language': [],
      'reply_or_mixed_wrong_language': [], 'figures_wrong': [], 'figure_errors': 0, 'unit_errors': 0,
      'script_units': 100, 'figure_sentences': 0, 'turns': [{'turn': 6, 'final_ms': 500}],
    };
    final c = choiceOf([r, r, fun, fun], const {},
        unmeasured: {'qwen-audio-3.1-asr-flash-streaming': 'not run in this test'})['recognizer'] as JsonMap;
    // The ranking first, so that a fault in the flag shows as the ranking it turns.
    expect(c['ranking'], ['fun-asr-realtime', 'qwen3-asr-flash-realtime']);
    expect((c['verdicts'] as JsonMap)['fun-asr-realtime'], 'eligible');
    final turn = (r['turns'] as List<Object?>).single as JsonMap;
    expect([r['stalled_turns'], turn['stalled'], turn['stalled_values'], turn['final_ms']],
        [[6], ['final'], ['final_ms'], 400]);
  });

  test('E: a row wholly in a pause counts in the speed measures; unvoiced, it puts the voice p95 over', () {
    // Codex's case. s1, the turn's row, to its true end: its first clause 500 ms and its voice at the mixer 800 ms
    // after it. s2, from 80,000 to 90,000, wholly in the pause after the clip: it overlaps no clip. Its first clause
    // 600 ms after its own end; no voice (both tries timed out, not cut by Stop). Text [500, 600]: median 500, p95
    // 600 (nearest rank of two: the second). Voice [800, over]: the p95 over. With a round trip of 370 ms the voice's
    // limits are 1,600 + 1,110 = 2,710 and 2,500 + 1,110 = 3,610: outside. (Before the fix s2 counted in no measure:
    // voice 800 / 800, inside.)
    const models = {'recognizer': 'qwen3-asr-flash-realtime', 'translator': 'qwen-mt-lite',
      'voice': 'qwen3-tts-flash-realtime'};
    final r = score(callOf(models, [
      row('s1', '在博尔顿见我。', 16000, 47520, 2970, 300),
      {'type': 'sentence_update', 'id': 's1', 'first_text_ms': 500, 'first_audio_mixer_ms': 800},
      {'type': 'trace', 'event': 'voice_request', 'at_ms': 3700, 'id': 's1', 'attempt': 1, 'outcome': 'ok',
        'first_audio_ms': 200},
      row('s2', '好。', 80000, 90000, 5625, 250),
      {'type': 'sentence_update', 'id': 's2', 'first_text_ms': 600},
      {'type': 'trace', 'event': 'voice_request', 'at_ms': 8225, 'id': 's2', 'attempt': 1, 'outcome': 'timeout',
        'ms': 2000},
      {'type': 'trace', 'event': 'voice_request', 'at_ms': 10225, 'id': 's2', 'attempt': 2, 'outcome': 'timeout',
        'ms': 2000},
    ]), oneTurn());
    expect(r['rows_outside_clips'], 1);
    expect(r['translation_ms'], {'median': 500, 'p95': 600, 'n': 2});
    expect(r['first_audio_mixer_ms'], {'median': 800, 'p95': 'over', 'n': 2});
    expect(r['first_audio_from_request_ms'], {'median': 200, 'p95': 'over', 'n': 2});
    // Its final, 250 ms after its own end; the turn's, 300.
    expect(r['final_text_ms'], {'median': 250, 'p95': 300, 'n': 2});
    final g = gateOf(r, 370);
    expect([(g['translated_text'] as JsonMap)['inside'], (g['voice_start'] as JsonMap)['inside'], g['inside']],
        [true, false, false]);
  });
}
