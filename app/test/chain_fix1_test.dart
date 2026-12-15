// P1b-5, fix round 1 (`reviews/p1b-5-list.md`): the speed gate's measures and the long replay's checks. Each expected
// value is the case of the list or worked by hand in the comment, never read off the code under test.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/store/journal.dart';

import '../tool/measure.dart';
import '../tool/measure_chain.dart';
import '../tool/measure_long.dart';
import '../tool/measure_run.dart';
import 'fakes/json_map.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('lt2_chain_fix1_'));
  tearDown(() => dir.deleteSync(recursive: true));

  CallRecord callOf(Map<String, String> models, List<Map<String, Object?>> lines, {String? recording}) =>
      CallRecord.fold('c', [
        jsonEncode({'type': 'session_start', 'models': models, 'recording': ?recording}),
        for (final l in lines) jsonEncode(l),
      ]);
  Map<String, Object?> score(CallRecord call, List<Turn> turns) =>
      scoreCall(call, File(joinPath(dir.path, 'c.jsonl')), turns);

  group('point 5: every sentence row counts in the speed gate', () {
    // One turn of 32,000 frames whose speech ends at 31,520: after the 1 s lead it runs from 16,000, its true end at
    // 47,520. The recognizer splits it: s1 from 16,000 to 30,000 (its own end, 1,000 ms into the call), s2 from 30,000
    // to 47,520 (the true end, 2,100 ms into the call).
    List<Turn> splitTurn() => turnsOf(File(joinPath(dir.path, 'm.json'))
      ..writeAsStringSync(jsonEncode({
        'turns': [
          {'turn': 6, 'source_language': 'zh', 'source': '在博尔顿见我。', 'reference': 'Meet me in Bolton.',
            'frames': 32000, 'speech_end_frame': 31520},
        ],
      })));
    Map<String, Object?> row(String id, int start, int end, int monoEnd, int finalMs) => {
          'type': 'sentence', 'id': id, 'heard_text': 'x', 'lang': 'zh', 'start_sample': start, 'end_sample': end,
          'heard_final_ms': finalMs, 'speech_end_mono_ms': monoEnd,
        };
    const models = {'recognizer': 'qwen3-asr-flash-realtime', 'translator': 'qwen-mt-lite',
      'voice': 'qwen3-tts-flash-realtime'};

    test('a fast first row no longer hides the second', () {
      // s1: final 200 ms, first clause 300 ms, voice at the mixer 900 ms after its own end; s2: 250, 2,500 and 3,200
      // ms after the true end. Each row's values: final [200, 250], text [300, 2,500], voice [900, 3,200]; by nearest
      // rank of two, the median is the first and the p95 the second. Read from the first row moved to the true end,
      // the text was 300 - (47,520 - 30,000) / 16 = 300 - 1,095 = -795.
      final t = splitTurn();
      final r = score(callOf(models, [
        row('s1', 16000, 30000, 1000, 200),
        {'type': 'sentence_update', 'id': 's1', 'first_text_ms': 300, 'first_audio_mixer_ms': 900},
        row('s2', 30000, 47520, 2100, 250),
        {'type': 'sentence_update', 'id': 's2', 'first_text_ms': 2500, 'first_audio_mixer_ms': 3200},
      ]), t);
      expect(r['final_text_ms'], {'median': 200, 'p95': 250, 'n': 2});
      expect(r['translation_ms'], {'median': 300, 'p95': 2500, 'n': 2});
      expect(r['first_audio_mixer_ms'], {'median': 900, 'p95': 3200, 'n': 2});
      // The translator's own share: 300 - 200 = 100 and 2,500 - 250 = 2,250.
      expect(r['translator_own_ms'], {'median': 100, 'p95': 2250, 'n': 2});
    });

    test('a second row without voice is over and puts the p95 over', () {
      // s1 voiced (its try gave audio 500 ms after the request, 900 ms at the mixer); s2's two tries timed out, no
      // audio, not cut by Stop: over in both voice measures. Values [500, over] and [900, over]: the p95 over.
      final t = splitTurn();
      final r = score(callOf(models, [
        row('s1', 16000, 30000, 1000, 200),
        {'type': 'sentence_update', 'id': 's1', 'first_text_ms': 300, 'first_audio_mixer_ms': 900},
        {'type': 'trace', 'event': 'voice_request', 'at_ms': 1800, 'id': 's1', 'attempt': 1, 'outcome': 'ok',
          'first_audio_ms': 500},
        row('s2', 30000, 47520, 2100, 250),
        {'type': 'sentence_update', 'id': 's2', 'first_text_ms': 600},
        {'type': 'trace', 'event': 'voice_request', 'at_ms': 4700, 'id': 's2', 'attempt': 1, 'outcome': 'timeout',
          'ms': 2000},
        {'type': 'trace', 'event': 'voice_request', 'at_ms': 6700, 'id': 's2', 'attempt': 2, 'outcome': 'timeout',
          'ms': 2000},
      ]), t);
      expect(r['first_audio_from_request_ms'], {'median': 500, 'p95': 'over', 'n': 2});
      expect(r['first_audio_mixer_ms'], {'median': 900, 'p95': 'over', 'n': 2});
    });

    test("stalls are matched per row: a stall in the second row's translation leaves only that row out", () {
      // As the first case, with a stall from 2.5 to 3.0 s of the call. s1's spans end by 1.9 s (its voice at the mixer
      // at 1,000 + 900): all kept. s2's translation runs 2,100 to 4,600, its own share 2,350 to 4,600 and its voice
      // at the mixer 2,100 to 5,300: left out; its final, 2,100 to 2,350, kept. Text [300], voice [900], final [200,
      // 250]; the turn lists the three held up.
      final t = splitTurn();
      final r = score(callOf(models, [
        row('s1', 16000, 30000, 1000, 200),
        {'type': 'sentence_update', 'id': 's1', 'first_text_ms': 300, 'first_audio_mixer_ms': 900},
        row('s2', 30000, 47520, 2100, 250),
        {'type': 'sentence_update', 'id': 's2', 'first_text_ms': 2500, 'first_audio_mixer_ms': 3200},
        {'type': 'trace', 'event': 'mic', 'at_ms': 3000, 'state': 'resumed', 'gap_ms': 500, 'sample': 1},
      ]), t);
      expect(r['translation_ms'], {'median': 300, 'p95': 300, 'n': 1});
      expect(r['first_audio_mixer_ms'], {'median': 900, 'p95': 900, 'n': 1});
      expect(r['final_text_ms'], {'median': 200, 'p95': 250, 'n': 2});
      expect(((r['turns'] as List<Object?>).single as JsonMap)['stalled'],
          ['first_audio_mixer', 'translation', 'translator_own']);
    });
  });

  test('point 13: the voice inside and the text outside is outside (chain-3)', () {
    // chain-3 (CHANGELOG): round trip 374 ms, so the text's limits are 1,000 + 748 and 1,800 + 748 = 1,748 / 2,548,
    // the voice's 1,600 + 1,122 and 2,500 + 1,122 = 2,722 / 3,622. Text 1,574 / 2,679: its p95 over. Voice 2,149 /
    // 3,478: inside. The run is outside.
    final g = gateOf({
      'translation_ms': {'median': 1574, 'p95': 2679, 'n': 38},
      'first_audio_mixer_ms': {'median': 2149, 'p95': 3478, 'n': 38},
    }, 374);
    expect([(g['translated_text'] as JsonMap)['inside'], (g['voice_start'] as JsonMap)['inside'], g['inside']],
        [false, true, false]);
  });

  group('the long replay (fix round 1)', () {
    // The joined manifest: turn 1 (clip 1, English) at 16,000, 16,000 frames, 1 s after; turn 2 (clip 2, Chinese) at
    // 48,000, 16,000 frames, 1.5 s after; turn 3 (clip 3, Chinese) at 88,000, 32,000 frames, 6 s after. Its full
    // length: 88,000 + 32,000 + 6,000 ms (96,000 samples) = 216,000 samples, 13,500 ms. Alone (1 s of lead, 6 s
    // between clips): clip 1 at 16,000, clip 2 at 16,000 + 16,000 + 96,000 = 128,000, clip 3 at 128,000 + 16,000 +
    // 96,000 = 240,000.
    Map<String, Object?> clip(int n, String lang, int frames) => {'turn': n, 'source_language': lang, 'source': 'x',
          'reference': 'y', 'frames': frames, 'speech_end_frame': frames - 480};
    final clips = [clip(1, 'en', 16000), clip(2, 'zh', 16000), clip(3, 'zh', 32000)];
    final joined = <String, Object?>{
      'pauses_ms': [1000, 1500, 6000],
      'turns': [
        for (final (c, start, pause) in [(clips[0], 16000, 1000), (clips[1], 48000, 1500), (clips[2], 88000, 6000)])
          {...c, 'clip_turn': c['turn'], 'turn': c['turn'], 'start_sample': start, 'pause_after_ms': pause},
      ],
    };
    List<Turn> aloneTurns() => turnsOf(File(joinPath(dir.path, 'all3.json'))
      ..writeAsStringSync(jsonEncode({'turns': clips})));
    Map<String, Object?> row(String id, String lang, int start, int end, {int finalMs = 600, String? clock}) => {
          'type': 'sentence', 'id': id, 'heard_text': 'x', 'lang': lang, 'start_sample': start, 'end_sample': end,
          'heard_final_ms': finalMs, 'speech_end_mono_ms': end ~/ 16, 'timestamp': ?clock,
        };
    // Alone, run A heard clip 1 4,000 samples late at the start (250 ms: wrong); run B as the long replay (right).
    // Both heard clip 3 as one row, 0 to 32,000 from its start ([split3]: as two, 0 to 14,000 and 14,000 to 32,000).
    CallRecord aloneRun(int clip1Late, {bool split3 = false}) => callOf(const {}, [
          row('a1', 'en', 16000 + 480 + clip1Late, 16000 + 15520),
          row('a2', 'zh', 128000 + 320, 128000 + 15520),
          if (split3) ...[row('a3', 'zh', 240000, 254000), row('a4', 'zh', 254000, 272000)]
          else row('a3', 'zh', 240000, 240000 + 32000),
        ]);
    // The long replay: turn 1 right against run B only; turn 2 with no row and an echo drop of s1's voice (s1's voice
    // reached the mixer at 2,000 + 1,500 = 3,500 ms of the call and ended at 4,000); turn 3 heard as two rows that
    // touch, 0 to 14,000 and 14,000 to 32,000: by its outer span, 0 and 0 against the clip alone: right.
    // [more]: lines added at the end; [oneRow3]: turn 3 heard as one row, 0 to 32,000 from its start.
    List<Map<String, Object?>> lines({int echoStartMs = 3300, int? durationMs = 13500, bool overlap = false,
            bool rowInPause = false, bool oneRow3 = false, List<Map<String, Object?>> more = const []}) =>
        [
          row('s1', 'en', 16000 + 480, 16000 + 15520, clock: '2026-12-08T02:10:40.600'),
          {'type': 'sentence_update', 'id': 's1', 'translated_text': '谢谢。', 'speech_end_mono_ms': 2000,
            'first_audio_mixer_ms': 1500},
          {'type': 'trace', 'event': 'ignored', 'at_ms': 4600, 'reason': 'echo', 'heard_text': '谢谢。', 'echo_of': 's1',
            'start_sample': 48000 + 300, 'end_sample': 48000 + 15520, 'speech_start_mono_ms': echoStartMs,
            'voice_end_mono_ms': 4000},
          if (oneRow3) row('s2', 'zh', 88000, 88000 + 32000, finalMs: 700, clock: '2026-12-08T02:10:48.200')
          else ...[
            row('s2', 'zh', 88000, 88000 + 14000 + (overlap ? 800 : 0), finalMs: 300),
            row('s3', 'zh', 88000 + 14000, 88000 + 32000, finalMs: 700, clock: '2026-12-08T02:10:48.200'),
          ],
          if (rowInPause) row('s4', 'zh', 150000, 160000),
          ...more,
          if (durationMs != null) {'type': 'session_end', 'duration_ms': durationMs},
        ];
    // The call's recording (fix round 2, item F), `c.wav` next to the journal: [recorded] samples at 16 kHz, by
    // default the joined audio's 216,000; null: the call has none.
    Map<String, Object?> report(List<Map<String, Object?>> lines,
        {List<String> wire = const [], int? recorded = 216000, bool split3Alone = false}) {
      final run = Directory(joinPath(dir.path, 'run'))..createSync();
      if (recorded != null) {
        File(joinPath(run.path, 'c.wav')).writeAsBytesSync(wavBytes(Uint8List(recorded * 2), 16000));
      }
      return longReport(joined, callOf(const {}, lines, recording: recorded == null ? null : 'c.wav'),
          File(joinPath(run.path, 'c.jsonl')), wire, aloneTurns(),
          [aloneRun(4000, split3: split3Alone), aloneRun(0, split3: split3Alone)]);
    }

    test('passed: an echo drop that began while the voice sounded is apart, a split turn right by its outer span', () {
      final r = report(lines());
      final gate = r['gate'] as JsonMap;
      expect([gate['duplicate_cards'], gate['lost'], gate['echo_drops_apart'], gate['positions_wrong'],
          gate['rows_outside_clips'], gate['session_end'], gate['whole_length'], gate['passed']],
          [0, 0, 1, 0, 0, true, true, true]);
      expect(r['echo_drops_apart'], [
        {'turn': 2, 'echo_of': 's1', 'heard_text': '谢谢。', 'speech_start_mono_ms': 3300,
          'voice_first_audio_mono_ms': 3500, 'voice_end_mono_ms': 4000, 'dropped_at_ms': 4600},
      ]);
      final split = (r['split_turns'] as List<Object?>).single as JsonMap;
      expect([split['turn'], split['right'], split['inner_boundaries']], [3, true, 'not checked: no reference']);
    });

    test('point 18: a turn right only against the second hearing alone is right', () {
      // Turn 1 is 4,000 samples off run A and 0 off run B.
      expect(((report(lines())['positions_by_alone_run'] as List<Object?>)[0] as JsonMap)['1'], contains('start 4000'));
      expect((report(lines())['gate'] as JsonMap)['positions_wrong'], 0);
    });

    test('decision 2: an echo drop that began at or after the voice ended is a lost sentence', () {
      final gate = report(lines(echoStartMs: 4000))['gate'] as JsonMap;
      expect([gate['lost'], gate['echo_drops_apart'], gate['passed']], [1, 0, false]);
    });

    test('decision 3: a split turn whose rows overlap is not right', () {
      // s2 now ends 800 samples into s3; the outer span is still 0 and 0.
      final r = report(lines(overlap: true));
      expect([(r['gate'] as JsonMap)['positions_wrong'],
          ((r['split_turns'] as List<Object?>).single as JsonMap)['right']], [1, false]);
    });

    test('point 7: a run with no session_end, or shorter than the joined audio, does not pass', () {
      // Fix round 2, item F: the length is the recording's, not the wall clock's: one sample short is not whole.
      for (final (d, recorded) in [(null, 216000), (13500, 215999)]) {
        final gate = report(lines(durationMs: d), recorded: recorded)['gate'] as JsonMap;
        expect([gate['duplicate_cards'], gate['lost'], gate['positions_wrong'], gate['passed']], [0, 0, 0, false],
            reason: 'duration $d, recording $recorded samples');
      }
    });

    test('point 8: a row wholly in a pause fails the gate', () {
      // s4, 150,000 to 160,000: in the 6 s after turn 3 (120,000 to 216,000).
      final gate = report(lines(rowInPause: true))['gate'] as JsonMap;
      expect([gate['rows_outside_clips'], gate['lost'], gate['positions_wrong'], gate['passed']], [1, 0, 0, false]);
    });

    test("point 11: each turn's final text and the wall clock of its final, at the joined manifest's places", () {
      // Turn 1: its row ends on the true end, final 600 ms. Turn 3: its last row ends at 120,000, the true end at
      // 88,000 + 31,520 = 119,520: 480 samples (30 ms) after it, final 700 + 30 = 730 ms. Turn 2: no row.
      expect(report(lines())['finals'], [
        {'turn': 1, 'final_ms': 600, 'clock': '2026-12-08T02:10:40.600'},
        {'turn': 2, 'final_ms': null, 'clock': null},
        {'turn': 3, 'final_ms': 730, 'clock': '2026-12-08T02:10:48.200'},
      ]);
    });

    test('point 14: an error in a wire line is read from its decoded message', () {
      String l(int t, String msg) => jsonEncode({'t_ms': t, 'dir': '<<', 'msg': msg});
      final wire = [
        l(100, 'S1 {"type":"session.updated","session":{}}'),
        l(200, 'S1 {"type":"error","error":{"code":"InvalidParameter","message":"x"}}'),
      ];
      expect(errorLines(wire), [wire[1]]);
    });

    test('point 15: the position is compared in samples: 3,200 is within, 3,201 is not', () {
      Position at(int d) => positionOf([(d, 16000)], [(0, 16000)])!;
      expect([isRight(at(3200)), isRight(at(3201)), isRight(at(3215))], [true, false, false]);
    });

    // Fix round 2 (`reviews/p1b-5-fixes-decision.md`), items F to H and J.
    test("item F: the full length is the call's recording, not its wall clock", () {
      // Codex's case: the joined audio is 13.5 s (216,000 samples). A 2 s stall of the replay (9.0 to 11.0 s of the
      // call, in the last pause), then Stop on a refusal after 12.5 s were fed: the wall clock says 14.5 s, the
      // recording holds 12.5 s, 200,000 samples. Not whole, not passed. (Before the fix: 14.5 s, whole, passed.)
      const stall = {'type': 'trace', 'event': 'mic', 'at_ms': 11000, 'state': 'resumed', 'gap_ms': 2000,
        'sample': 144000};
      final cut = report(lines(durationMs: 14500, more: [stall]), recorded: 200000)['gate'] as JsonMap;
      expect([cut['recording_samples'], cut['joined_length_samples'], cut['whole_length'], cut['passed']],
          [200000, 216000, false, false]);
      // A whole run: the recording holds the 216,000 samples. Passed.
      final whole = report(lines())['gate'] as JsonMap;
      expect([whole['recording_samples'], whole['whole_length'], whole['passed']], [216000, true, true]);
      // No recording, or one that stopped (its file still whole): not whole.
      expect((report(lines(), recorded: null)['gate'] as JsonMap)['whole_length'], false);
      const stopped = {'type': 'trace', 'event': 'recording', 'state': 'stopped', 'samples': 100000, 'error': 'full'};
      expect([for (final k in ['whole_length', 'passed']) (report(lines(more: [stopped]))['gate'] as JsonMap)[k]],
          [false, false]);
    });

    test('item G: a turn with an echo drop at or after the voice ended is lost, even with an early one', () {
      // Codex's case: turn 2 has no row; two echo drops of s1's voice, which ended at 4,000 ms: one began at 3,850, the
      // other at 4,050. Lost 1, none apart. (Before the fix the early drop counted the turn apart: lost 0.)
      const late = {'type': 'trace', 'event': 'ignored', 'at_ms': 4700, 'reason': 'echo', 'heard_text': '谢谢。',
        'echo_of': 's1', 'start_sample': 48000 + 4000, 'end_sample': 48000 + 15520, 'speech_start_mono_ms': 4050,
        'voice_end_mono_ms': 4000};
      final r = report(lines(echoStartMs: 3850, more: [late]));
      expect([(r['gate'] as JsonMap)['lost'], (r['gate'] as JsonMap)['echo_drops_apart'], r['lost_turns'],
          r['echo_drops_apart']], [1, 0, [2], <Object?>[]]);
      // Only the early drop: apart, as before.
      final early = report(lines(echoStartMs: 3850));
      expect([(early['gate'] as JsonMap)['lost'], (early['gate'] as JsonMap)['echo_drops_apart']], [0, 1]);
    });

    test("item H: the long report's spreads leave out the turns counted apart; n counts the rows", () {
      // Turn 2 is counted apart (its echo drop began at 3,300, before the voice ended at 4,000). The three rows, each
      // from its end (fix round 1, point 5): s1, turn 1's row, ends on the true end; s2, turn 3's first row, from its
      // own end; s3, turn 3's last row, ends 480 samples (30 ms) after the true end. Final text: 600, 300, 700 + 30:
      // [300, 600, 730], median 600 and p95 730 (nearest rank of three). First clause: 1,000, 900, 1,200 + 30: [900,
      // 1,000, 1,230]. Voice at the mixer: 1,500, 1,600, 2,000 + 30: [1,500, 1,600, 2,030]. Each n 3. (Before the
      // fix turn 2 was a fourth value, over: n 4, the p95 over.)
      final r = report(lines(more: [
        {'type': 'sentence_update', 'id': 's1', 'first_text_ms': 1000},
        {'type': 'sentence_update', 'id': 's2', 'first_text_ms': 900, 'first_audio_mixer_ms': 1600},
        {'type': 'sentence_update', 'id': 's3', 'first_text_ms': 1200, 'first_audio_mixer_ms': 2000},
      ]));
      expect((r['gate'] as JsonMap)['echo_drops_apart'], 1);
      expect([r['final_text_ms'], r['translation_ms'], r['first_audio_mixer_ms']], [
        {'median': 600, 'p95': 730, 'n': 3},
        {'median': 1000, 'p95': 1230, 'n': 3},
        {'median': 1600, 'p95': 2030, 'n': 3},
      ]);
    });

    test("item J: a split turn's entry gives each hearing alone's rows", () {
      // Turn 3 heard as one row here (0 to 32,000 samples from its start), as two in both hearings alone (0 to 14,000
      // and 14,000 to 32,000 from the clip's start): split only in the reference. Its entry shows the reference's two
      // rows for each hearing alone.
      final r = report(lines(oneRow3: true), split3Alone: true);
      final split = (r['split_turns'] as List<Object?>).single as JsonMap;
      expect([split['turn'], split['right'], split['rows_samples'], split['alone_rows_samples']], [
        3, true, ['[(0, 32000)]'], ['[(0, 14000), (14000, 32000)]', '[(0, 14000), (14000, 32000)]'],
      ]);
    });
  });
}
