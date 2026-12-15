// P1b-5, step 0: the five open points of P1b-4's last check (CHANGELOG, the coordinator's section on P1b-4, "The
// first step of P1b-5"), in the measuring tools. Each expected value is the case of that list or worked by hand in
// the comment, never read off the code under test.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/store/journal.dart';

import '../tool/measure.dart';
import '../tool/measure_choice.dart';
import '../tool/measure_run.dart';
import '../tool/measure_wire.dart';
import 'fakes/json_map.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('lt2_measure_step0_'));
  tearDown(() => dir.deleteSync(recursive: true));

  // One turn of 16,000 frames whose speech ends at 15,520: joined with 1 s of lead, its true end is sample 31,520.
  List<Turn> oneTurn() => turnsOf(File(joinPath(dir.path, 'm.json'))
    ..writeAsStringSync(jsonEncode({
      'turns': [
        {'turn': 1, 'source_language': 'en', 'source': 'Which city?', 'reference': '哪个城市？', 'frames': 16000,
          'speech_end_frame': 15520},
      ],
    })));
  CallRecord callOf(Map<String, String> models, List<Map<String, Object?>> lines) => CallRecord.fold('c', [
        jsonEncode({'type': 'session_start', 'models': models}),
        for (final l in lines) jsonEncode(l),
      ]);
  // The sentence ends its speech at 1,000 ms of the call (its own end is the true end), its final 100 ms later.
  Map<String, Object?> row(Turn t) => {
        'type': 'sentence', 'id': 's1', 'heard_text': 'Which city?', 'lang': 'en', 'start_sample': t.start,
        'end_sample': t.trueEnd, 'heard_final_ms': 100, 'speech_end_mono_ms': 1000,
      };
  // A stall from 1.6 to 7.6 s: the stand-in microphone resumed at 7,600 ms after 6,000 ms.
  const stall = {'type': 'trace', 'event': 'mic', 'at_ms': 7600, 'state': 'resumed', 'gap_ms': 6000, 'sample': 1};
  Map<String, Object?> score(CallRecord call, List<Turn> turns) =>
      scoreCall(call, File(joinPath(dir.path, 'c.jsonl')), turns);

  group('point 1: a request with no end and a stall', () {
    test('both translation tries time out under the stall: the turn is left out of the translation measures', () {
      // The final at 1.1 s; the translation's two tries run from 1.1 s and time out at 8.1 s (one trace at the end,
      // 7,000 ms after its start): the stall overlaps that span. No clause, so no voice: the mixer's first audio
      // waited on the same span and is left out too, and so is the first audio from the request, which never came
      // (P1b-5 fix round 1, point 17: it was `{median: over, p95: over, n: 1}`). The final (1.0 to 1.1 s) is before
      // the stall: kept.
      final turns = oneTurn();
      final r = score(callOf({'translator': 'qwen3.8-flash'}, [
        row(turns.first),
        {'type': 'trace', 'event': 'translate_request', 'at_ms': 8100, 'id': 's1', 'attempts': 2,
          'outcome': 'timeout', 'ms': 7000},
        stall,
      ]), turns);
      expect(r['final_text_ms'], {'median': 100, 'p95': 100, 'n': 1});
      expect([(r['translation_ms'] as JsonMap)['n'], (r['translator_own_ms'] as JsonMap)['n']], [0, 0]);
      expect([(r['first_audio_from_request_ms'] as JsonMap)['n'], (r['first_audio_mixer_ms'] as JsonMap)['n']], [0, 0]);
      expect(((r['turns'] as List<Object?>).single as JsonMap)['stalled'],
          ['first_audio', 'first_audio_mixer', 'translation', 'translator_own']);
    });

    test('both voice tries time out under the stall: the turn is left out of the two first-audio measures', () {
      // The first clause at 1.5 s (500 ms after the end of speech), its request done at 2.0 s; the voice's two tries
      // run 1.5 to 3.5 s and 3.5 to 5.5 s, each timing out after 2,000 ms, inside the stall. The translation (1.0 to
      // 1.5 s) and the translator's share (1.1 to 1.5 s) end before the stall: kept, 500 ms.
      final turns = oneTurn();
      final r = score(callOf({'voice': 'qwen3-tts-flash-realtime'}, [
        row(turns.first),
        {'type': 'sentence_update', 'id': 's1', 'translated_text': '哪个城市？', 'first_text_ms': 500},
        {'type': 'trace', 'event': 'translate_request', 'at_ms': 2000, 'id': 's1', 'attempts': 1, 'outcome': 'ok',
          'ms': 900},
        {'type': 'trace', 'event': 'voice_request', 'at_ms': 3500, 'id': 's1', 'attempt': 1, 'outcome': 'timeout',
          'ms': 2000},
        {'type': 'trace', 'event': 'voice_request', 'at_ms': 5500, 'id': 's1', 'attempt': 2, 'outcome': 'timeout',
          'ms': 2000},
        stall,
      ]), turns);
      expect([(r['first_audio_from_request_ms'] as JsonMap)['n'], (r['first_audio_mixer_ms'] as JsonMap)['n']], [0, 0]);
      expect(r['translation_ms'], {'median': 500, 'p95': 500, 'n': 1});
      expect(((r['turns'] as List<Object?>).single as JsonMap)['stalled'], ['first_audio', 'first_audio_mixer']);
    });

    test("choiceOf leaves a turn's stalled measure out of the voice's median", () {
      // The HTTPS voice: 700 ms on turn 1, and 9,000 ms on turns 2 and 3, both stalled on their first audio: its
      // median is 700 and it ranks first. Counted with the stalled turns, its median would be 9,000, after 900.
      Map<String, Object?> voice(String m, List<Map<String, Object?>> turns) => {'model': m, 'stage': 'voice',
            'voiced': 3, 'voice_sentences': 3, 'voices_clearing_floor': 3, 'turns': turns};
      final c = choiceOf([
        voice('qwen3-tts-flash', [
          {'turn': 1, 'first_audio_ms': 700},
          // The turn's values a stall held up, as scoreCall gives them since P1b-5's fix round 2 (item D).
          {'turn': 2, 'first_audio_ms': 9000, 'stalled': ['first_audio'], 'stalled_values': ['first_audio_ms']},
          {'turn': 3, 'first_audio_ms': 9000, 'stalled': ['first_audio', 'first_audio_mixer'],
            'stalled_values': ['first_audio_ms']},
        ]),
        voice('qwen3-tts-flash-realtime', [for (final n in [1, 2, 3]) {'turn': n, 'first_audio_ms': 900}]),
      ], const {});
      expect((c['voice'] as JsonMap)['ranking'], ['qwen3-tts-flash', 'qwen3-tts-flash-realtime']);
    });
  });

  group('point 2: the scores before the choice; a model the plan lets go unmeasured', () {
    Map<String, Object?> rec(String m) => {
          'model': m, 'stage': 'recognizer', 'full_wrong_language': [], 'reply_or_mixed_wrong_language': [],
          'figures_wrong': [], 'figure_errors': 0, 'unit_errors': 0, 'script_units': 100, 'figure_sentences': 14,
          'turns': [{'turn': 1, 'final_ms': 900}],
        };
    const qaudio = 'qwen-audio-3.1-asr-flash-streaming', why = 'the keys do not reach it';
    final twoEach = [for (final m in ['qwen3-asr-flash-realtime', 'fun-asr-realtime']) ...[rec(m), rec(m)]];

    test('two recognizers twice each, the third named unmeasured: ranked, the third "not measured"', () {
      // Equal on every count and on time (900 ms each): section 3's order, qwen3 first.
      final c = choiceOf(twoEach, const {}, unmeasured: {qaudio: why});
      final r = c['recognizer'] as JsonMap;
      expect(r['ranking'], ['qwen3-asr-flash-realtime', 'fun-asr-realtime']);
      expect((r['verdicts'] as JsonMap)[qaudio], 'not measured: the keys do not reach it');
      expect(unmeasuredOf(['$qaudio=$why']), {qaudio: why});
      expect(() => unmeasuredOf([qaudio]), throwsFormatException);
      expect(() => choiceOf(twoEach, const {}, unmeasured: {'fun-asr-realtime': why}),
          throwsA(isA<StateError>().having((e) => e.message, 'message', contains('fun-asr-realtime has runs'))));
    });

    test('the same without the option: the scores file is written, the choice is not made, the exit is 65', () {
      final out = File(joinPath(dir.path, 'scores.json'));
      expect(writeScores(twoEach, const {}, out: out), 65);
      final written = jsonDecode(out.readAsStringSync()) as JsonMap;
      expect((written['runs'] as List<Object?>).length, 4);
      expect((written['choice'] as JsonMap)['not_made'], contains('$qaudio (0 runs)'));
      expect(writeScores(twoEach, const {}, unmeasured: {qaudio: why}, out: out), 0);
    });

    test('one message names every recognizer without exactly two runs', () {
      // qwen3 heard once, qwen-audio-3.1 twice, fun-asr never.
      expect(() => choiceOf([rec('qwen3-asr-flash-realtime'), rec(qaudio), rec(qaudio)], const {}),
          throwsA(isA<StateError>().having((e) => e.message, 'message',
              allOf(contains('qwen3-asr-flash-realtime (1 run)'), contains('fun-asr-realtime (0 runs)')))));
    });
  });

  group('point 4: the wire summary reads numbers as the app does', () {
    String l(int t, String dir, String msg) => jsonEncode({'t_ms': t, 'dir': dir, 'msg': msg});

    test('a number sent as a string is a number', () {
      // Fix round 2's point 2 case with the time as a string: ready at 2 s with 2 s of replay, the server at 3,500
      // ms at 4 s: 4,000 of microphone audio against 3,500: 500 behind.
      final one = LagBasis.ofTraces([
        {'event': 'connection', 'at_ms': 2000, 'state': 'open', 'first_sample': 0, 'replay_ms': 2000},
      ], 600);
      final s = wireSummary([
        l(0, '--', 'S1 connect /api-ws/v1/realtime?model=qwen3-asr-flash-realtime'),
        l(1000, '--', 'S1 open'),
        l(2000, '<<', 'S1 {"type":"session.updated","session":{}}'),
        l(4000, '<<', 'S1 {"type":"input_audio_buffer.speech_stopped","audio_end_ms":"3500","item_id":"A"}'),
      ], basis: one);
      expect(s['qwen3-asr-flash-realtime']!['server_lag_ms'], {'median': 500, 'max': 500});
      // The task protocol's end_time as a string: ready at 1.5 s, 1,000 ms of replay; at 5.5 s the server names
      // 5,000 ms: 1,000 + 4,000 of microphone audio, none behind.
      final t = wireSummary([
        l(1000, '--', 'S1 connect /api-ws/v1/inference?model='),
        l(1100, '--', 'S1 open'),
        l(1200, '>>', 'S1 {"header":{"action":"run-task"},"payload":{"model":"fun-asr-realtime"}}'),
        l(1500, '<<', 'S1 {"header":{"event":"task-started"},"payload":{}}'),
        l(5500, '<<', 'S1 {"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"begin_time":3000,'
            '"end_time":"5000","text":"a","sentence_end":true}}}}'),
      ], basis: [LagBasis(1000, [], 600)]);
      expect(t['fun-asr-realtime']!['server_lag_ms'], {'median': 0, 'max': 0});
    });

    test('a connection with no ready event gives no lag', () {
      final s = wireSummary([
        l(0, '--', 'S1 connect /api-ws/v1/realtime?model=qwen3-asr-flash-realtime'),
        l(1000, '--', 'S1 open'),
        l(4000, '<<', 'S1 {"type":"input_audio_buffer.speech_stopped","audio_end_ms":3500,"item_id":"A"}'),
      ]);
      expect(s['qwen3-asr-flash-realtime']!.containsKey('server_lag_ms'), isFalse);
    });

    test('a failed connect is not an attempt: the attempt keeps its time and its model', () {
      // A realtime recognizer's attempts at 0 and 59.9 s, the second failing at 61 s (Dart's error names the URL):
      // two requests, both in the minute from 0.
      const url = "'https://dashscope.aliyuncs.com:0/api-ws/v1/realtime?model=qwen3-asr-flash-realtime#'";
      final s = wireSummary([
        l(0, '--', 'S1 connect /api-ws/v1/realtime?model=qwen3-asr-flash-realtime'),
        l(500, '--', 'S1 open'),
        l(59900, '--', 'S2 connect /api-ws/v1/realtime?model=qwen3-asr-flash-realtime'),
        l(61000, '!!', 'S2 connect failed: WebSocketException: Connection to $url was not upgraded to websocket'),
      ]);
      expect([s['qwen3-asr-flash-realtime']!['requests'], s['qwen3-asr-flash-realtime']!['busiest_minute']], [2, 2]);
      // A task recognizer's attempt at 59.9 s that fails at 61 s counts at 59.9 s: in the minute from 0.
      final t = wireSummary([
        l(0, '--', 'S1 connect /api-ws/v1/inference?model='),
        l(100, '--', 'S1 open'),
        l(200, '>>', 'S1 {"header":{"action":"run-task"},"payload":{"model":"fun-asr-realtime"}}'),
        l(59900, '--', 'S2 connect /api-ws/v1/inference?model='),
        l(61000, '!!', 'S2 connect failed: SocketException: Connection reset by peer'),
      ]);
      expect([t['fun-asr-realtime']!['requests'], t['fun-asr-realtime']!['busiest_minute']], [2, 2]);
    });
  });

  test('point 5: an eligible model with no time left ranks after the timed ones equal to it on the counts', () {
    RecognizerRun run({int replies = 0, List<int> finals = const []}) => RecognizerRun(fullMisses: const {},
        replyMisses: replies, figureWrong: 0, figureErrors: 0, unitErrors: 0, scriptUnits: 100, figureSentences: 14,
        finals: finals);
    // qwen3 has no time left and no wrong reply; fun-asr is timed with one wrong reply; qwen-audio is timed and
    // equal to qwen3 on the counts. The counts rank first: qwen-audio, then qwen3, then fun-asr.
    final c = chooseRecognizer({
      'qwen3-asr-flash-realtime': [run(), run()],
      'qwen-audio-3.1-asr-flash-streaming': [run(finals: [1200]), run(finals: [1200])],
      'fun-asr-realtime': [run(replies: 1, finals: [800]), run(finals: [800])],
    });
    expect(c.ranking, ['qwen-audio-3.1-asr-flash-streaming', 'qwen3-asr-flash-realtime', 'fun-asr-realtime']);
    expect(c.verdicts['qwen3-asr-flash-realtime'],
        'eligible; no time left (every one stalled): ranks after the timed models that are equal to it on the counts');
  });
}
