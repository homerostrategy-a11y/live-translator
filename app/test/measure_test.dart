// P1b-4: the scoring tool of the measured run (`tool/measure*.dart`). Expected values come from PLAN-DETAIL's rules
// ("How P1b chooses", "Speed gate") and from worked examples counted by hand, never from the code under test.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/store/journal.dart';

import '../tool/measure.dart';
import '../tool/measure_choice.dart';
import '../tool/measure_run.dart';
import '../tool/measure_text.dart';
import '../tool/measure_wire.dart';
import 'fakes/fake_wire.dart' show fixture;
import '../tool/replay_engine.dart' show overLimit;
import 'fakes/json_map.dart';

Uint8List pcmOf(List<int> samples) {
  final b = ByteData(samples.length * 2);
  for (final (i, v) in samples.indexed) {
    b.setInt16(i * 2, v, Endian.little);
  }
  return b.buffer.asUint8List();
}

RecognizerRun recRun({Set<int> full = const {}, int replies = 0, int figures = 0, int? figureErrors, int units = 0,
        int median = 900}) =>
    RecognizerRun(fullMisses: full, replyMisses: replies, figureWrong: figures, figureErrors: figureErrors ?? figures,
        unitErrors: units, scriptUnits: 100, figureSentences: 14, finals: [median, median, median]);

void main() {
  group('units of a hearing', () {
    test('case, punctuation and spacing do not count; Han characters and words are units', () {
      expect(scoreUnits('Are we meeting at the station tomorrow afternoon?'),
          ['are', 'we', 'meeting', 'at', 'the', 'station', 'tomorrow', 'afternoon']);
      expect(scoreUnits('我们明天下午在车站见面。'), ['我', '们', '明', '天', '下', '午', '在', '车', '站', '见', '面']);
      expect(scoreUnits('这个deadline是明天。'), ['这', '个', 'deadline', '是', '明', '天']);
      expect(scoreUnits('OK。'), scoreUnits('Okay.'));
      expect(scoreUnits("Let's go"), ["let's", 'go']);
    });

    test('numbers are values, in digits or in words, in both languages', () {
      expect(scoreUnits('The rent is four thousand five hundred yuan a month.'),
          ['the', 'rent', 'is', '4500', 'yuan', 'a', 'month']);
      expect(scoreUnits('The rent is 4,500 yuan a month.'),
          scoreUnits('The rent is four thousand five hundred yuan a month.'));
      expect(scoreUnits('一共是三百八十块。'), ['1', '共', '是', '380', '块']);
      expect(scoreUnits('一共是380块。'), scoreUnits('一共是三百八十块。'));
      expect(scoreUnits('我们公司有一百五十个员工。'), scoreUnits('我们公司有150个员工。'));
      expect(scoreUnits('第三层有十七个房间。'), ['第', '3', '层', '有', '17', '个', '房', '间']);
      expect(scoreUnits('这个月电费涨了百分之二十。'), ['这', '个', '月', '电', '费', '涨', '了', '20', '%']);
      expect(scoreUnits('The price went up by 15 percent.'), scoreUnits('The price went up by fifteen %.'));
      expect(scoreUnits('My flight lands on December 20th.'), scoreUnits('My flight lands on December twentieth.'));
      expect(scoreUnits('twenty-five boxes and one hundred fifty'), ['25', 'boxes', 'and', '150']);
      expect(scoreUnits('It costs 299 dollars.'), ['it', 'costs', '299', 'dollars']);
      expect(scoreUnits('It costs two hundred and ninety nine dollars.'), scoreUnits('It costs 299 dollars.'));
      expect(scoreUnits('boxes and one bag'), ['boxes', 'and', '1', 'bag'], reason: 'an "and" outside a number stays');
      expect(scoreUnits('两点'), ['2', '点']);
      expect(zhValue('八千'), 8000);
      expect(zhValue('两万五千'), 25000);
      expect(zhValue('一一零'), 110);
    });

    test('edit distance: substitutions, insertions and deletions count one each', () {
      expect(editDistance('kitten'.split(''), 'sitting'.split('')), 3);
      expect(editDistance(['a', 'b'], []), 2);
      expect(editDistance([], ['a']), 1);
      expect(editDistance(['在', '波', '士', '顿'], ['在', '博', '尔', '顿']), 2);
    });
  });

  group('the voice floor', () {
    test('the length a text needs: 4 characters a second for Chinese, 2.5 words a second for English', () {
      expect(neededSeconds('我们明天下午在车站见面吗？', chinese: true), 12 / 4);
      expect(neededSeconds('We are meeting at the station tomorrow afternoon.', chinese: false), 8 / 2.5);
      expect(neededSeconds('它要299美元。', chinese: true), 5 / 4, reason: 'a number counts as one character');
    });

    test('the share of 100 ms frames above -50 dBFS', () {
      // 1 s at 24 kHz: 0.5 s of a tone at RMS 707 (-33 dBFS), then 0.5 s of silence.
      final half = [for (var i = 0; i < 12000; i++) (1000 * math.sin(i * 0.3)).round(), ...List.filled(12000, 0)];
      expect(loudShare(pcmOf(half), 24000), 0.5);
      // RMS 35 is -59 dBFS: no frame counts.
      expect(loudShare(pcmOf([for (var i = 0; i < 4800; i++) (50 * math.sin(i * 0.3)).round()]), 24000), 0);
      // A last frame of 50 ms counts as a frame: 2 frames of 3, a loud tail.
      expect(loudShare(pcmOf([...List.filled(2400, 0), ...List.filled(2400, 2000), ...List.filled(1200, 2000)]), 24000),
          2 / 3);
      expect(loudShare(Uint8List(0), 24000), isNull);
      // A constant 184 is -45 dBFS: every frame counts.
      expect(loudShare(pcmOf(List.filled(4800, 184)), 24000), 1);
      expect(VoiceScore(1, 1.6, 3.2, 0.5).clears, isTrue, reason: 'half the length and half the frames: on the floor');
      expect(VoiceScore(1, 1.5, 3.2, 0.9).clears, isFalse, reason: 'under half the length');
      // Fix round 1, point 26 (the coordinator's decision 1): the upper edge is twice the length plus 0.5 s.
      expect(VoiceScore(1, 7.0, 3.2, 0.9).clears, isFalse, reason: 'over twice the length plus 0.5 s (6.9 s)');
      expect(VoiceScore(1, 6.8, 3.2, 0.9).clears, isTrue, reason: 'over twice the length, under 6.9 s');
      expect(VoiceScore(1, 0.96, 0.4, 0.9).clears, isTrue,
          reason: 'run A, the realtime "Okay.": 0.96 s against 0.4 s, edge 1.3 s');
      // Point 31: a voice cut off mid-sentence does not clear the floor.
      expect(VoiceScore(1, 3.0, 3.2, 0.9, broken: true).clears, isFalse);
      expect(VoiceScore(1, 3.0, 3.2, 0.4).clears, isFalse, reason: 'under half the frames above -50 dBFS');
    });
  });

  group('turns and rows', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('lt2_measure_'));
    tearDown(() => dir.deleteSync(recursive: true));

    File manifest() => File(joinPath(dir.path, 'm.json'))
      ..writeAsStringSync(jsonEncode({
        'turns': [
          {'turn': 1, 'source_language': 'en', 'source': 'Twelve boxes.', 'reference': '十二箱。', 'frames': 16000,
            'speech_end_frame': 15520, 'kind': 'figures'},
          {'turn': 2, 'source_language': 'zh', 'source': '这个deadline是明天。', 'reference': 'x', 'frames': 8000,
            'speech_end_frame': 7520, 'kind': 'mixed'},
          {'turn': 3, 'source_language': 'zh', 'source': '好的。', 'reference': 'Okay.', 'frames': 4000,
            'speech_end_frame': 3520},
        ],
      }));

    test('where each clip lies in the joined recording: 1 s of lead, then each clip and 6 s', () {
      final turns = turnsOf(manifest());
      expect(turns.map((t) => (t.start, t.trueEnd, t.kind, t.full)),
          [(16000, 31520, 'figures', true), (128000, 135520, 'mixed', false), (232000, 235520, 'full', true)]);
    });

    test('a run scored: rows to their clips, language, units, figures, the final from the true end', () {
      final turns = turnsOf(manifest());
      Map<String, Object?> row(String id, String text, String lang, int start, int end, int finalMs) => {
            'type': 'sentence', 'id': id, 'heard_text': text, 'lang': lang, 'start_sample': start, 'end_sample': end,
            'heard_final_ms': finalMs,
          };
      final call = CallRecord.fold('c', [
        jsonEncode({'type': 'session_start', 'models': {'recognizer': 'r1', 'rehear': 'qwen3-asr-flash'}}),
        // Turn 1 heard as "12 boxes" ending 1,600 samples (100 ms) after the true end, its final 900 ms after it.
        jsonEncode(row('s1', '12 boxes.', 'en', 16500, 33120, 900)),
        // Turn 2, mixed, heard in English: passes; one unit wrong ("deadlines").
        jsonEncode(row('s2', '这个deadlines是明天。', 'en', 128500, 135520, 700)),
        // Turn 3 (a full sentence) is not heard; a sound in the pause after it is.
        jsonEncode(row('s3', 'Uh.', 'en', 300000, 301600, 500)),
        // A sound that starts where turn 2's clip ends overlaps no clip: outside.
        jsonEncode(row('s4', 'Hm.', 'en', 136000, 137600, 400)),
      ]);
      final r = scoreCall(call, File(joinPath(dir.path, 'c.jsonl')), turns);
      expect([r['stage'], r['model'], r['rows_outside_clips']], ['recognizer', 'r1', 2]);
      // Fix round 1, point 3: a row outside every clip goes to no turn, so turn 3 stays lost.
      expect(r['turns_lost'], [3], reason: 'the sound in the pause rescues no clip');
      expect(r['full_wrong_language'], [3], reason: 'a lost turn did not get the right language');
      expect(r['reply_or_mixed_wrong_language'], isEmpty);
      expect([r['unit_errors'], r['script_units']], [0 + 1 + 2, 2 + 6 + 2],
          reason: 'turn 2: "deadlines"; turn 3 lost: its 2 units');
      expect(r['figures_wrong'], isEmpty, reason: '"12 boxes" carries twelve boxes');
      final finals = [for (final t in r['turns'] as List<Object?>) (t as JsonMap)['final_ms']];
      expect(finals.first, 1000, reason: '900 ms after the recognizer end, which lay 100 ms after the true end');
    });
  });

  group('the choice', () {
    test('recognizer: a full-sentence miss counts only when both runs give it', () {
      final c = chooseRecognizer({
        'qwen3-asr-flash-realtime': [recRun(full: {3}), recRun(full: {5})],
        'fun-asr-realtime': [recRun(full: {3}), recRun(full: {3, 4})],
      });
      expect(c.ranking, ['qwen3-asr-flash-realtime']);
      expect(c.verdicts['fun-asr-realtime'], contains('turns [3]'));
    });

    test('recognizer floors: wrong units under 10%, a wrong figure in at most 1 sentence, in each run', () {
      final c = chooseRecognizer({
        'qwen3-asr-flash-realtime': [recRun(units: 10), recRun()],
        'qwen-audio-3.1-asr-flash-streaming': [recRun(units: 9, figures: 1), recRun(figures: 1)],
        'fun-asr-realtime': [recRun(), recRun(figures: 2)],
      });
      expect(c.ranking, ['qwen-audio-3.1-asr-flash-streaming']);
    });

    test('recognizer ranking: replies, then figures, then units, then the final; 50 ms is a tie to section 3 order',
        () {
      expect(chooseRecognizer({
        'qwen3-asr-flash-realtime': [recRun(replies: 1), recRun()],
        'fun-asr-realtime': [recRun(figures: 1, units: 9), recRun(figures: 1)],
      }).ranking, ['fun-asr-realtime', 'qwen3-asr-flash-realtime'], reason: 'fewer wrong replies first');
      expect(chooseRecognizer({
        'qwen3-asr-flash-realtime': [recRun(units: 3), recRun()],
        'fun-asr-realtime': [recRun(units: 1), recRun()],
      }).ranking.first, 'fun-asr-realtime', reason: 'then fewer wrong units');
      expect(chooseRecognizer({
        'fun-asr-realtime': [recRun(median: 850), recRun(median: 850)],
        'qwen3-asr-flash-realtime': [recRun(median: 900), recRun(median: 900)],
      }).ranking.first, 'qwen3-asr-flash-realtime', reason: '50 ms apart: a tie, to the first in section 3');
      expect(chooseRecognizer({
        'fun-asr-realtime': [recRun(median: 839), recRun(median: 839)],
        'qwen3-asr-flash-realtime': [recRun(median: 900), recRun(median: 900)],
      }).ranking.first, 'fun-asr-realtime', reason: '61 ms faster');
    });

    test('voice: every sentence voiced and on its floor; the faster first audio; 50 ms is a tie to HTTPS', () {
      VoiceRun v(int median, {int clearing = 36}) =>
          VoiceRun(voiced: 36, sentences: 36, clearing: clearing, firstAudio: List.filled(36, median));
      expect(chooseVoice({'qwen3-tts-flash': v(1000), 'qwen3-tts-flash-realtime': v(950)}).ranking.first,
          'qwen3-tts-flash');
      expect(chooseVoice({'qwen3-tts-flash': v(1000), 'qwen3-tts-flash-realtime': v(949)}).ranking.first,
          'qwen3-tts-flash-realtime');
      expect(chooseVoice({'qwen3-tts-flash': v(500, clearing: 35), 'qwen3-tts-flash-realtime': v(949)}).ranking,
          ['qwen3-tts-flash-realtime']);
      expect(chooseVoice(
          {'qwen3-tts-flash': VoiceRun(voiced: 35, sentences: 36, clearing: 35, firstAudio: [1])}).ranking,
          isEmpty, reason: 'a sentence without voice is under the floor');
    });

    test('translator: at most 2 mistranslated; then fewer; then fewer figure differences; a tie to the chat model', () {
      const figures = {'qwen-mt-lite': 0, 'qwen-mt-flash': 0, 'qwen3.8-flash': 0};
      expect(chooseTranslator({'qwen-mt-lite': 3, 'qwen-mt-flash': 2, 'qwen3.8-flash': 2}, figures),
          ['qwen3.8-flash', 'qwen-mt-flash']);
      expect(chooseTranslator({'qwen-mt-lite': 1, 'qwen-mt-flash': 2, 'qwen3.8-flash': 2}, figures).first,
          'qwen-mt-lite');
      expect(chooseTranslator({'qwen-mt-lite': 1, 'qwen-mt-flash': 1, 'qwen3.8-flash': 1},
          {'qwen-mt-lite': 1, 'qwen-mt-flash': 0, 'qwen3.8-flash': 1}).first, 'qwen-mt-flash');
      expect(chooseTranslator({'qwen-mt-lite': 0, 'qwen-mt-flash': 0}, {'qwen-mt-lite': 0, 'qwen-mt-flash': 0}),
          ['qwen-mt-lite', 'qwen-mt-flash'], reason: 'two MT models tied: section 3 order');
      expect(chooseTranslator({}, figures), isEmpty, reason: 'without the vote nothing is ranked');
    });
  });

  // Fix round 1 of P1b-4: one test (or case) per point, each with its expected value worked by hand from the plan or
  // the finding's case.
  group('fix round 1', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('lt2_measure_fix1_'));
    tearDown(() => dir.deleteSync(recursive: true));

    // Each turn: (n, kind, lang, source, frames, speech end); joined with 1 s of lead and 6 s between.
    List<Turn> turnsFor(List<(int, String?, String, String, int, int)> ts) => turnsOf(File(joinPath(dir.path, 'm.json'))
      ..writeAsStringSync(jsonEncode({
        'turns': [
          for (final (n, kind, lang, source, frames, end) in ts)
            {'turn': n, 'kind': ?kind, 'source_language': lang, 'source': source, 'reference': '', 'frames': frames,
              'speech_end_frame': end},
        ],
      })));
    Map<String, Object?> row(String id, String text, String lang, int start, int end, {int finalMs = 600}) => {
          'type': 'sentence', 'id': id, 'heard_text': text, 'lang': lang, 'start_sample': start, 'end_sample': end,
          'heard_final_ms': finalMs, 'speech_end_mono_ms': end ~/ 16,
        };
    CallRecord callOf(Map<String, String> models, List<Map<String, Object?>> lines) => CallRecord.fold('c', [
          jsonEncode({'type': 'session_start', 'models': models}),
          for (final l in lines) jsonEncode(l),
        ]);
    Map<String, Object?> score(CallRecord call, List<Turn> turns, {List<String>? wire}) =>
        scoreCall(call, File(joinPath(dir.path, 'c.jsonl')), turns, wire: wire);

    test('point 2: a failed re-hearing (off_pair, no reheard) has the wrong language', () {
      final turns = turnsFor([(24, 'figures', 'zh', '一共是三百八十块。', 22240, 22080)]);
      final r = score(callOf({'recognizer': 'r1'}, [
        {'type': 'sentence', 'id': 's1', 'lang': 'zh', 'heard_text': 'สวัสดีครับ', 'start_sample': 16000,
          'end_sample': 32000, 'heard_final_ms': 600, 'off_pair': true},
        {'type': 'sentence_update', 'id': 's1', 'state': 'not_translated', 'reason': 'off_pair'},
      ]), turns);
      expect(r['language_right'], 0);
      expect(r['full_wrong_language'], [24]);
      // Re-heard into the pair, it has the language re-hearing gave it.
      final ok = score(callOf({'recognizer': 'r1'}, [
        {'type': 'sentence', 'id': 's1', 'lang': 'zh', 'heard_text': 'สวัสดีครับ', 'start_sample': 16000,
          'end_sample': 32000, 'heard_final_ms': 600, 'off_pair': true},
        {'type': 'sentence_update', 'id': 's1', 'heard_text': '一共是三百八十块。', 'lang': 'zh', 'reheard': true},
      ]), turns);
      expect(ok['language_right'], 1);
    });

    // Points 5, 18 and 19: wrong figures counted, not sentences; the scoring's wiring end to end.
    final filler = (1, null, 'en', 'The quick brown fox jumps over the lazy dog while the cat sleeps on the warm '
        'mat near the door of the old house by the river.', 40000, 39520);
    const chairs = (35, 'figures', 'en', 'We need 60 chairs and 6 tables.', 30000, 29520);
    List<Map<String, Object?>> heardAs(List<Turn> turns, String thirtyFive) => [
          row('s1', turns[0].source, 'en', turns[0].start, turns[0].trueEnd),
          row('s2', thirtyFive, 'en', turns[1].start, turns[1].trueEnd),
        ];

    test('points 5 and 18: the ranking counts the wrong figures; the floor counts the sentences', () {
      final turns = turnsFor([filler, chairs]);
      final a = score(
          callOf({'recognizer': 'qwen3-asr-flash-realtime'}, heardAs(turns, 'We need 16 chairs and 7 tables.')), turns);
      final b = score(callOf({'recognizer': 'fun-asr-realtime'},
          heardAs(turns, 'We need 16 chairs and 6 tables okay then.')), turns);
      expect([a['figures_wrong'], b['figures_wrong']], [[35], [35]], reason: 'one sentence with a wrong figure each');
      expect([a['figure_errors'], b['figure_errors']], [4, 2],
          reason: 'A: 60 and 6 missing, 16 and 7 added; B: 60, 16');
      expect([a['unit_errors'], b['unit_errors']], [2, 3], reason: 'A: two numbers; B: one number and two words');
      // Point 19: choiceOf on a small set of runs, two of each recognizer: B keeps more figures and ranks first. (Fix
      // round 2, point 9: every recognizer of section 3 is there; the third heard as A, tied with it, goes after it.)
      final q = {...a, 'model': 'qwen-audio-3.1-asr-flash-streaming'};
      final c = choiceOf([a, a, q, q, b, b], const {});
      expect((c['recognizer'] as JsonMap)['ranking'],
          ['fun-asr-realtime', 'qwen3-asr-flash-realtime', 'qwen-audio-3.1-asr-flash-streaming']);
      expect(chooseRecognizer({
        'qwen3-asr-flash-realtime': [recRun(figures: 1, figureErrors: 1), recRun()],
        'fun-asr-realtime': [recRun(figures: 1, figureErrors: 2, units: 0), recRun()],
      }).ranking, ['qwen3-asr-flash-realtime', 'fun-asr-realtime'], reason: 'equal on replies, fewer wrong figures');
      expect(chooseRecognizer({
        'qwen3-asr-flash-realtime': [recRun(figures: 1, figureErrors: 1, units: 1), recRun()],
        'fun-asr-realtime': [recRun(figureErrors: 0, units: 5), recRun()],
      }).ranking, ['fun-asr-realtime', 'qwen3-asr-flash-realtime'], reason: 'figures outrank units');
    });

    test('point 19: the wiring of scoreCall: full and reply misses apart, translation figures, the voice by language',
        () {
      final turns = turnsFor([(3, null, 'en', 'Which city?', 16000, 15520), (8, 'reply', 'zh', '好的。', 8000, 7520)]);
      final rec = score(callOf({'recognizer': 'r1'}, [
        row('s1', '哪个城市？', 'zh', turns[0].start, turns[0].trueEnd),
        row('s2', 'Okay.', 'en', turns[1].start, turns[1].trueEnd),
      ]), turns);
      expect([rec['full_wrong_language'], rec['reply_or_mixed_wrong_language']], [[3], [8]]);
      final figures = turnsFor([(31, 'figures', 'en', 'My flight lands on December 20th.', 16000, 15520)]);
      final tr = score(callOf({'translator': 'qwen-mt-lite'}, [
        row('s1', 'My flight lands on December 20th.', 'en', figures[0].start, figures[0].trueEnd),
        {'type': 'sentence_update', 'id': 's1', 'translated_text': '我的航班12月21日降落。'},
      ]), figures);
      expect(tr['translation_figure_differences'], [31], reason: 'the 20th became the 21st');
    });

    // Points 25 and 19: each row's audio against its own translation; an English row's translation is Chinese.
    test('points 25 and 19: a turn of two rows, each voice judged on its own text', () {
      final turns =
          turnsFor([(1, null, 'en', 'Okay. We are meeting at the station tomorrow afternoon.', 64000, 63520)]);
      final audio = Directory(joinPath(dir.path, 'a'))..createSync();
      String wav(String name, double seconds) {
        File(joinPath(audio.path, '$name.wav'))
            .writeAsBytesSync(wavBytes(pcmOf(List.filled((24000 * seconds).round(), 2000)), 24000));
        return 'a/$name.wav';
      }

      final t = turns.first;
      final r = score(callOf({'voice': 'qwen3-tts-flash'}, [
        row('s1', 'Okay.', 'en', t.start, t.start + 16000),
        {'type': 'sentence_update', 'id': 's1', 'translated_text': '好的。', 'voice_wav': wav('s1', 0.3)},
        row('s2', 'We are meeting at the station tomorrow afternoon.', 'en', t.start + 24000, t.trueEnd),
        {'type': 'sentence_update', 'id': 's2', 'translated_text': '我们明天下午在车站见面。', 'voice_wav': wav('s2', 3.0)},
      ]), turns);
      // 好的: 2 characters, 0.5 s at 4 a second, band 0.25 to 1.5 s: 0.3 s clears (as English words it would need
      // 0.8 s, band from 0.4 s: it would not). 11 characters: 2.75 s, band 1.375 to 6.0 s: 3.0 s clears.
      expect([r['voice_sentences'], r['voiced'], r['voices_clearing_floor']], [2, 2, 2]);
    });

    test('point 6: a sentence\'s first audio is its failed tries\' ms plus the time of the try that gave audio', () {
      final call = callOf({'voice': 'v'}, [
        {'type': 'trace', 'event': 'voice_request', 'id': 's1', 'attempt': 1, 'outcome': 'timeout', 'ms': 2000},
        {'type': 'trace', 'event': 'voice_request', 'id': 's1', 'attempt': 2, 'outcome': 'ok', 'first_audio_ms': 600},
        {'type': 'trace', 'event': 'voice_request', 'id': 's2', 'attempt': 1, 'outcome': 'ok', 'first_audio_ms': 700},
        {'type': 'trace', 'event': 'voice_request', 'id': 's3', 'attempt': 1, 'outcome': 'timeout', 'ms': 2000},
        {'type': 'trace', 'event': 'voice_request', 'id': 's3', 'attempt': 2, 'outcome': 'timeout', 'ms': 2000},
      ]);
      expect(voiceFirstAudio(call), {'s1': 2600, 's2': 700}, reason: 's3 gave no audio: over the limit');
    });

    test('point 7: the 50 ms tie is with the fastest remaining median', () {
      expect(chooseRecognizer({
        'qwen3-asr-flash-realtime': [recRun(median: 1000), recRun(median: 1000)],
        'qwen-audio-3.1-asr-flash-streaming': [recRun(median: 960), recRun(median: 960)],
        'fun-asr-realtime': [recRun(median: 920), recRun(median: 920)],
      }).ranking, ['qwen-audio-3.1-asr-flash-streaming', 'fun-asr-realtime', 'qwen3-asr-flash-realtime']);
      VoiceRun v(int median) => VoiceRun(voiced: 2, sentences: 2, clearing: 2, firstAudio: [median, median]);
      expect(chooseVoice({'qwen3-tts-flash': v(1000), 'qwen3-tts-flash-realtime': v(960), 'x-voice': v(920)}).ranking,
          ['qwen3-tts-flash-realtime', 'x-voice', 'qwen3-tts-flash'], reason: 'one not in section 3 is listed after');
    });

    test('point 4: a recognizer without exactly two runs stops the choice, named', () {
      expect(() => chooseRecognizer({'fun-asr-realtime': [recRun()], 'qwen3-asr-flash-realtime': [recRun(), recRun()]}),
          throwsA(isA<StateError>().having((e) => e.message, 'message', contains('fun-asr-realtime (1 runs)'))));
      expect(() => chooseRecognizer({'fun-asr-realtime': [recRun(), recRun(), recRun()]}),
          throwsA(isA<StateError>().having((e) => e.message, 'message', contains('fun-asr-realtime (3 runs)'))));
    });

    test('point 32: each key of the votes must be a translator of the runs', () {
      Map<String, Object?> tr(String m) => {'model': m, 'stage': 'translator', 'translation_figure_differences': []};
      final runs = [tr('qwen-mt-lite'), tr('qwen-mt-flash'), tr('qwen3.8-flash')];
      expect(() => choiceOf(runs, const {'a': 0, 'b': 0, 'c': 0}), throwsA(isA<StateError>()));
      expect(((choiceOf(runs,
        const {'qwen-mt-lite': 1, 'qwen-mt-flash': 2, 'qwen3.8-flash': 1})['translator'] as JsonMap)
          ['ranking'] as List<Object?>).first, 'qwen3.8-flash');
    });

    test('points 8, 21 and 30: numbers by value, Chinese numerals as the app reads them, "1st" one word', () {
      expect(scoreUnits('It costs 299.00 dollars.'), scoreUnits('It costs 299 dollars.'));
      expect(scoreUnits('押金是8千元'), scoreUnits('押金是八千元'));
      expect(scoreUnits('押金是8千元'), ['押', '金', '是', '8000', '元']);
      expect(zhValue('三百八'), 380);
      expect(zhValue('一百五'), 150);
      expect(zhValue('两万五'), 25000);
      expect(zhValue('三百零八'), 308);
      expect(scoreUnits('百分之百'), ['100', '%']);
      expect(scoreUnits('千万小心'), ['千', '万', '小', '心'], reason: 'unit characters with no digit stay characters');
      // Fix round 2, point 18: a lone 十 is a character, as the other unit characters with no digit are.
      expect(scoreUnits('十个人'), ['十', '个', '人']);
      expect(scoreUnits('十七个人'), ['17', '个', '人']);
      expect(neededSeconds('due on the 1st of next month.', chinese: false), 7 / 2.5, reason: 'seven words, 1st one');
    });

    test('point 14: translation and the mixer\'s first audio from the manifest\'s end, as final text', () {
      final turns = turnsFor([(1, null, 'en', 'Which city?', 16000, 15520)]);
      final t = turns.first;
      // The row ends 1,600 samples (100 ms) after the true end; its clause came 900 ms after the row's end.
      final r = score(callOf({'translator': 'qwen-mt-lite'}, [
        row('s1', 'Which city?', 'en', t.start, t.trueEnd + 1600, finalMs: 300),
        {'type': 'sentence_update', 'id': 's1', 'translated_text': '哪个城市？', 'first_text_ms': 900,
          'first_audio_mixer_ms': 1500},
      ]), turns);
      expect((r['translation_ms'] as JsonMap)['median'], 1000);
      expect((r['first_audio_mixer_ms'] as JsonMap)['median'], 1600);
      expect((r['translator_own_ms'] as JsonMap)['median'], 600, reason: 'a difference of two times on one clock');
    });

    test('point 28: the stalls listed; a turn a stall overlaps is counted apart', () {
      final turns =
          turnsFor([(1, null, 'en', 'Which city?', 16000, 15520), (3, null, 'en', 'Which city?', 16000, 15520)]);
      // Turn 1's true end is at 1,970 ms of the call and its final 600 ms later; a stall from 2,000 to 2,500 ms
      // overlaps it. Turn 3's times are at 9,000 ms and later: not stalled.
      final r = score(callOf({'recognizer': 'r1'}, [
        row('s1', 'Which city?', 'en', turns[0].start, turns[0].trueEnd, finalMs: 600),
        row('s2', 'Which city?', 'en', turns[1].start, turns[1].trueEnd, finalMs: 800),
        {'type': 'trace', 'event': 'mic', 'at_ms': 2500, 'state': 'resumed', 'gap_ms': 500, 'sample': 32000},
      ]), turns);
      expect(r['stalls'], [{'at_ms': 2500, 'gap_ms': 500, 'sample': 32000}]);
      expect(r['stalled_turns'], [1]);
      expect(r['final_text_ms'], {'median': 800, 'p95': 800, 'n': 1}, reason: 'turn 1 left out');
      final c = choiceOf([for (final m in recognizerOrder) ...[{...r, 'model': m}, {...r, 'model': m}]], const {});
      expect(((c['recognizer'] as JsonMap)['verdicts'] as JsonMap)['qwen3-asr-flash-realtime'], 'eligible');
    });

    String l(int t, String dir, String msg) => jsonEncode({'t_ms': t, 'dir': dir, 'msg': msg});

    test('point 11: every error shape of the fixtures is counted, from each connection\'s start', () {
      int errorsOf(String text, {bool socket = false}) {
        final lines = socket
            ? [
                l(0, '--', 'S1 connect /api-ws/v1/realtime?model=m'),
                for (final (i, m) in const LineSplitter().convert(text).indexed) l(i + 1, '<<', 'S1 $m'),
              ]
            : [
                l(0, '>>', 'POST#1 /p {"model":"m"}'),
                l(1, '<<', 'POST#1 HTTP 400 port 5000'),
                l(2, '<<', 'POST#1 piece 1 (${text.length} bytes) $text'),
              ];
        return wireSummary(lines)['m']!['error_events'] as int;
      }

      for (final f in ['compatible_error.json', 'compatible_refused.json', 'dashscope_error.json',
          'tts_instructions_refused.json', 'qwen_tts_http_error.sse', 'qwen_tts_http_refused.sse']) {
        expect(errorsOf(fixture(f)), 1, reason: f);
      }
      for (final f in ['qwen_asr_realtime_error.jsonl', 'qwen_asr_realtime_failed.jsonl',
          'qwen_asr_realtime_refused.jsonl',
          'fun_asr_realtime_refused.jsonl', 'task_failed.jsonl', 'qwen_tts_realtime_refused.jsonl']) {
        expect(errorsOf(fixture(f), socket: true), 1, reason: f);
      }
      for (final f in ['qwen_tts_http.sse', 'qwen_chat_flash.sse', 'qwen_mt_lite.sse', 'qwen_mt_clauses.sse',
          'qwen_asr_flash.json']) {
        expect(errorsOf(fixture(f)), 0, reason: f);
      }
      for (final f in ['qwen_asr_realtime.jsonl', 'fun_asr_realtime.jsonl', 'qwen_audio_asr_streaming.jsonl',
          'qwen_tts_realtime.jsonl']) {
        expect(errorsOf(fixture(f), socket: true), 0, reason: f);
      }
      expect(errorsOf('{"type":"response.done","response":{"status":"failed","status_details":{}}}', socket: true), 1);
      // A realtime voice refused before its first commit, and a task recognizer before its run-task, are counted.
      final s = wireSummary([
        l(0, '--', 'S1 connect /api-ws/v1/realtime?model=qwen3-tts-flash-realtime'),
        l(5, '<<', 'S1 ${const LineSplitter().convert(fixture('qwen_tts_realtime_refused.jsonl'))[1]}'),
        l(10, '--', 'S2 connect /api-ws/v1/inference'),
        l(12, '<<', 'S2 {"header":{"event":"task-failed","error_code":"x"},"payload":{}}'),
        l(15, '>>', 'S2 {"header":{"action":"run-task"},"payload":{"model":"fun-asr-realtime"}}'),
      ]);
      expect(s['qwen3-tts-flash-realtime']!['error_events'], 1);
      expect(s['fun-asr-realtime']!['error_events'], 1);
    });

    test('point 13: a warm-up with its port; one without: the first new port is unknown, not open', () {
      final closed = wireSummary([
        l(0, '<<', 'HEAD /: HTTP 404 port 4000'), // answered with Connection: close
        l(10, '>>', 'POST#1 /p {"model":"m"}'),
        l(300, '<<', 'POST#1 HTTP 200 port 4001'),
      ])['m']!;
      expect([closed['on_a_new_connection'], closed['on_an_unknown_connection']], [1, 0]);
      final failed = wireSummary([
        l(0, '<<', 'HEAD /: HTTP 404 port -'),
        l(10, '>>', 'POST#1 /p {"model":"m"}'),
        l(20, '!!', 'POST#1 failed: SocketException: reset'),
        l(30, '>>', 'POST#2 /p {"model":"m"}'),
        l(530, '<<', 'POST#2 HTTP 200 port 5001'),
        l(600, '>>', 'POST#3 /p {"model":"m"}'),
        l(700, '<<', 'POST#3 HTTP 200 port 5001'),
      ])['m']!;
      expect([failed['on_a_new_connection'], failed['on_an_unknown_connection'], failed['to_headers_ms_unknown'],
          failed['to_headers_ms_open']], [0, 1, 500, 100]);
    });

    test('point 20: finals out of order, from the wire log, per connection', () {
      final s = wireSummary([
        l(0, '--', 'S1 connect /api-ws/v1/realtime?model=qwen3-asr-flash-realtime'),
        l(100, '<<', 'S1 {"type":"input_audio_buffer.speech_stopped","audio_end_ms":4000,"item_id":"B"}'),
        l(110, '<<', 'S1 {"type":"input_audio_buffer.speech_stopped","audio_end_ms":2000,"item_id":"A"}'),
        l(200, '<<',
            'S1 {"type":"conversation.item.input_audio_transcription.completed","item_id":"B","transcript":"b"}'),
        l(300, '<<',
            'S1 {"type":"conversation.item.input_audio_transcription.completed","item_id":"A","transcript":"a"}'),
        l(400, '--', 'S2 connect /api-ws/v1/inference?model=fun-asr-realtime'),
        l(500, '<<', 'S2 {"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"begin_time":3000,'
            '"end_time":4000,"text":"b","sentence_end":true}}}}'),
        l(600, '<<', 'S2 {"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"begin_time":1000,'
            '"end_time":2000,"text":"a","sentence_end":true}}}}'),
        l(700, '<<', 'S2 {"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"begin_time":5000,'
            '"end_time":6000,"text":"c","sentence_end":true}}}}'),
      ]);
      expect(s['qwen3-asr-flash-realtime']!['finals_out_of_order'], 1);
      expect(s['fun-asr-realtime']!['finals_out_of_order'], 1);
    });

    test('point 22: the lag from the connection\'s start, plus its replay, less the hand commits\' silence', () {
      // The connection was ready with 1,000 ms to replay; one commit went 15,000 ms later (fix round 2, point 3: where
      // its trace puts it): 600 ms of silence at the server's 16,000 ms. At 20,000 ms after ready (point 2: the
      // origin), the server names its audio to 19,000 ms, 600 of them silence: it has 18,400 ms of the 21,000 the
      // microphone gave: 2,600 behind.
      final basis = LagBasis.ofTraces([
        {'event': 'connection', 'at_ms': 1000, 'state': 'open', 'first_sample': 0, 'replay_ms': 1000},
        {'event': 'commit', 'at_ms': 16000, 'start_sample': 16000},
      ], 600);
      expect(basis.single.commitsAtMs, [16000]);
      final s = wireSummary([
        l(500, '--', 'S1 connect /api-ws/v1/realtime?model=qwen3-asr-flash-realtime'),
        l(900, '--', 'S1 open'),
        l(1000, '<<', 'S1 {"type":"session.updated","session":{}}'),
        l(21000, '<<', 'S1 {"type":"input_audio_buffer.speech_stopped","audio_end_ms":19000,"item_id":"A"}'),
      ], basis: basis);
      expect(s['qwen3-asr-flash-realtime']!['server_lag_ms'], {'median': 2600, 'max': 2600});
    });
  });

  // Fix round 2 of P1b-4 (`sessions/p1b-4/fix-round-2-list.md`): one test per point, each expected value worked by
  // hand from the list's case, never read off the code under test.
  group('fix round 2', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('lt2_measure_fix2_'));
    tearDown(() => dir.deleteSync(recursive: true));

    String l(int t, String dir, String msg) => jsonEncode({'t_ms': t, 'dir': dir, 'msg': msg});
    List<Turn> turnsFor(List<(int, String?, String, String, int, int)> ts) => turnsOf(File(joinPath(dir.path, 'm.json'))
      ..writeAsStringSync(jsonEncode({
        'turns': [
          for (final (n, kind, lang, source, frames, end) in ts)
            {'turn': n, 'kind': ?kind, 'source_language': lang, 'source': source, 'reference': '好的。', 'frames': frames,
              'speech_end_frame': end},
        ],
      })));
    Map<String, Object?> row(String id, String text, String lang, int start, int end,
            {int finalMs = 600, int? speechEndMs}) =>
        {
          'type': 'sentence', 'id': id, 'heard_text': text, 'lang': lang, 'start_sample': start, 'end_sample': end,
          'heard_final_ms': finalMs, 'speech_end_mono_ms': speechEndMs ?? end ~/ 16,
        };
    CallRecord callOf(Map<String, String> models, List<Map<String, Object?>> lines) => CallRecord.fold('c', [
          jsonEncode({'type': 'session_start', 'models': models}),
          for (final l in lines) jsonEncode(l),
        ]);
    Map<String, Object?> score(CallRecord call, List<Turn> turns) =>
        scoreCall(call, File(joinPath(dir.path, 'c.jsonl')), turns);

    test('point 1: every turn of the manifest counts for the voice; a lost turn is a sentence not cleared', () {
      final turns = turnsFor([for (var n = 1; n <= 36; n++) (n, 'reply', 'en', 'Okay.', 16000, 15520)]);
      final audio = Directory(joinPath(dir.path, 'a'))..createSync();
      File(joinPath(audio.path, 'v.wav')).writeAsBytesSync(wavBytes(pcmOf(List.filled(12000, 2000)), 24000));
      // 20 turns voiced, each 0.5 s for 好的 (2 characters: 0.5 s needed, band 0.25 to 1.5 s): each clears; 16 lost.
      final voiced = score(callOf({'voice': 'qwen3-tts-flash'}, [
        for (final t in turns.take(20)) ...[
          row('s${t.n}', 'Okay.', 'en', t.start, t.trueEnd),
          {'type': 'sentence_update', 'id': 's${t.n}', 'translated_text': '好的。', 'voice_wav': 'a/v.wav'},
        ],
      ]), turns);
      expect([voiced['voice_sentences'], voiced['voiced'], voiced['voices_clearing_floor']], [36, 20, 20]);
      // A run that crashed before its first clip: 36 sentences, none voiced.
      final crashed = score(callOf({'voice': 'qwen3-tts-flash-realtime'}, const []), turns);
      expect([crashed['voice_sentences'], crashed['voiced'], crashed['voices_clearing_floor']], [36, 0, 0]);
      final verdicts = ((choiceOf([voiced, crashed], const {})['voice'] as JsonMap)['verdicts'] as JsonMap);
      expect(verdicts, {
        'qwen3-tts-flash': 'under its floor: 20 of 36 voiced, 20 clear it',
        'qwen3-tts-flash-realtime': 'under its floor: 0 of 36 voiced, 0 clear it',
      });
    });

    test('point 2: the lag from the ready event; each journal basis to the connection that reached ready', () {
      // Socket open at 1 s, ready at 2 s with 2 s of replay, the server at 3.5 s at wall time 4 s: the microphone
      // had 2 s of replay and 2 s since: 4 s, the server 3.5 s: 0.5 s behind.
      final one = LagBasis.ofTraces([
        {'event': 'connection', 'at_ms': 2000, 'state': 'open', 'first_sample': 0, 'replay_ms': 2000},
      ], 600);
      final s = wireSummary([
        l(0, '--', 'S1 connect /api-ws/v1/realtime?model=qwen3-asr-flash-realtime'),
        l(1000, '--', 'S1 open'),
        l(2000, '<<', 'S1 {"type":"session.updated","session":{}}'),
        l(4000, '<<', 'S1 {"type":"input_audio_buffer.speech_stopped","audio_end_ms":3500,"item_id":"A"}'),
      ], basis: one);
      expect(s['qwen3-asr-flash-realtime']!['server_lag_ms'], {'median': 500, 'max': 500});
      // A socket that opens and fails its handshake: the journal has one open trace (1,000 ms of replay), and it is
      // the second socket's, ready at 1,500 ms; at 5,500 ms (4,000 after ready) the server names 5,000 ms: 5,000 of
      // microphone audio, none behind.
      final retry = LagBasis.ofTraces([
        {'event': 'connection', 'at_ms': 1500, 'state': 'failed', 'reason': 'x'},
        {'event': 'connection', 'at_ms': 1500, 'state': 'open', 'first_sample': 0, 'replay_ms': 1000},
      ], 600);
      final t = wireSummary([
        l(0, '--', 'S1 connect /api-ws/v1/inference'),
        l(100, '--', 'S1 open'),
        l(150, '>>', 'S1 {"header":{"action":"run-task"},"payload":{"model":"fun-asr-realtime"}}'),
        l(300, '<<', 'S1 {"header":{"event":"task-failed","error_code":"x"},"payload":{}}'),
        l(1000, '--', 'S2 connect /api-ws/v1/inference'),
        l(1100, '--', 'S2 open'),
        l(1200, '>>', 'S2 {"header":{"action":"run-task"},"payload":{"model":"fun-asr-realtime"}}'),
        l(1500, '<<', 'S2 {"header":{"event":"task-started"},"payload":{}}'),
        l(5500, '<<', 'S2 {"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"begin_time":3000,'
            '"end_time":5000,"text":"a","sentence_end":true}}}}'),
      ], basis: retry);
      expect(t['fun-asr-realtime']!['server_lag_ms'], {'median': 0, 'max': 0});
    });

    test('point 3: only the commit silence the server has passed is taken off, the commit where its trace puts it', () {
      // Ready at 1,000 ms of the call with no replay; the commit went at 17,000 ms: its 600 ms of silence begin at
      // the server's 16,000 ms. At wall time 18,000 ms after ready the server ends at 16,100 ms, 100 of them silence:
      // 16,000 ms of the microphone's 18,000: 2,000 behind.
      final basis = LagBasis.ofTraces([
        {'event': 'connection', 'at_ms': 1000, 'state': 'open', 'first_sample': 16000, 'replay_ms': 0},
        {'event': 'commit', 'at_ms': 17000, 'reason': 'cap', 'start_sample': 16000},
      ], 600);
      expect(basis.single.commitsAtMs, [16000]);
      final s = wireSummary([
        l(0, '--', 'S1 connect /api-ws/v1/realtime?model=qwen3-asr-flash-realtime'),
        l(500, '--', 'S1 open'),
        l(1000, '<<', 'S1 {"type":"session.updated","session":{}}'),
        l(19000, '<<', 'S1 {"type":"input_audio_buffer.speech_stopped","audio_end_ms":16100,"item_id":"A"}'),
      ], basis: basis);
      expect(s['qwen3-asr-flash-realtime']!['server_lag_ms'], {'median': 2000, 'max': 2000});
    });

    test('point 5: choiceOf reads the full-sentence and the reply misses, each from its own field', () {
      // fun misses full turn 3 in both runs: not eligible. qwen-audio misses full turn 5 in one run only: eligible,
      // no reply missed. qwen3 misses reply turn 8 once: eligible, ranked after qwen-audio (the times are equal, so
      // without that miss the tie would go to qwen3, first in section 3).
      Map<String, Object?> run(String model, List<int> full, List<int> replies) => {
            'model': model, 'stage': 'recognizer', 'full_wrong_language': full,
            'reply_or_mixed_wrong_language': replies, 'figures_wrong': [], 'figure_errors': 0, 'unit_errors': 0,
            'script_units': 100, 'figure_sentences': 14,
            'turns': [for (final n in [3, 5, 8]) {'turn': n, 'final_ms': 900}],
          };
      final c = choiceOf([
        run('qwen3-asr-flash-realtime', [], [8]), run('qwen3-asr-flash-realtime', [], []),
        run('qwen-audio-3.1-asr-flash-streaming', [5], []), run('qwen-audio-3.1-asr-flash-streaming', [], []),
        run('fun-asr-realtime', [3], []), run('fun-asr-realtime', [3], []),
      ], const {})['recognizer'] as JsonMap;
      expect(c['ranking'], ['qwen-audio-3.1-asr-flash-streaming', 'qwen3-asr-flash-realtime']);
      expect((c['verdicts'] as JsonMap)['fun-asr-realtime'],
        'wrong language on full sentences in both runs: turns [3]');
    });

    test('point 6: a model whose every time stalled ranks after those with times, and the verdict says why', () {
      RecognizerRun none() => RecognizerRun(fullMisses: const {}, replyMisses: 0, figureWrong: 0, figureErrors: 0,
          unitErrors: 0, scriptUnits: 100, figureSentences: 14, finals: const []);
      final c = chooseRecognizer({
        'qwen3-asr-flash-realtime': [none(), none()],
        'fun-asr-realtime': [recRun(median: 1500), recRun(median: 1500)],
      });
      expect(c.ranking, ['fun-asr-realtime', 'qwen3-asr-flash-realtime']);
      expect(c.verdicts['qwen3-asr-flash-realtime'], contains('no time left'));
      final v = chooseVoice({
        'qwen3-tts-flash': VoiceRun(voiced: 2, sentences: 2, clearing: 2, firstAudio: const []),
        'qwen3-tts-flash-realtime': VoiceRun(voiced: 2, sentences: 2, clearing: 2, firstAudio: const [900, 900]),
      });
      expect(v.ranking, ['qwen3-tts-flash-realtime', 'qwen3-tts-flash']);
      expect(v.verdicts['qwen3-tts-flash'], contains('no time left'));
    });

    test('point 7: a stall leaves out only the measures whose span it overlaps', () {
      // Speech ends at 1.0 s of the call, the final comes at 1.1 s; a stall from 1.7 to 2.2 s while the translation
      // request runs to 2.5 s, where the first clause comes. The final (100 ms) is kept; the translation is not.
      final turns = turnsFor([(1, null, 'en', 'Which city?', 16000, 15520)]);
      final t = turns.first;
      final r = score(callOf({'translator': 'qwen-mt-lite'}, [
        row('s1', 'Which city?', 'en', t.start, t.trueEnd, finalMs: 100, speechEndMs: 1000),
        {'type': 'sentence_update', 'id': 's1', 'translated_text': '哪个城市？', 'first_text_ms': 1500},
        {'type': 'trace', 'event': 'translate_request', 'at_ms': 2500, 'id': 's1', 'attempts': 1, 'outcome': 'ok',
          'ms': 1400},
        {'type': 'trace', 'event': 'mic', 'at_ms': 2200, 'state': 'resumed', 'gap_ms': 500, 'sample': 40000},
      ]), turns);
      expect(r['final_text_ms'], {'median': 100, 'p95': 100, 'n': 1});
      expect((r['translation_ms'] as JsonMap)['n'], 0);
      expect(r['stalled_turns'], [1]);
      expect(((r['turns'] as List<Object?>).single as JsonMap)['stalled'], ['translation', 'translator_own']);
    });

    test('point 9: every model of section 3 needs its runs; the ones missing are named', () {
      Map<String, Object?> rec(String m) => {
            'model': m, 'stage': 'recognizer', 'full_wrong_language': [], 'reply_or_mixed_wrong_language': [],
            'figures_wrong': [], 'figure_errors': 0, 'unit_errors': 0, 'script_units': 100, 'figure_sentences': 14,
            'turns': [{'turn': 1, 'final_ms': 900}],
          };
      final twoEach =
          [for (final m in ['qwen3-asr-flash-realtime', 'qwen-audio-3.1-asr-flash-streaming']) ...[rec(m), rec(m)]];
      expect(() => choiceOf(twoEach, const {}),
          throwsA(isA<StateError>().having((e) => e.message, 'message', contains('fun-asr-realtime'))));
      Map<String, Object?> voice(String m) => {'model': m, 'stage': 'voice', 'voiced': 1, 'voice_sentences': 1,
            'voices_clearing_floor': 1, 'turns': [{'turn': 1, 'first_audio_ms': 900}]};
      Map<String, Object?> tr(String m) => {'model': m, 'stage': 'translator', 'translation_figure_differences': []};
      expect(() => choiceOf([voice('qwen3-tts-flash'), tr('qwen-mt-lite'), tr('qwen3.8-flash')], const {}),
          throwsA(isA<StateError>().having((e) => e.message, 'message',
              allOf(contains('qwen3-tts-flash-realtime'), contains('qwen-mt-flash')))));
    });

    test('point 10: the ranking\'s wrong figures over every sentence, the floor over the figure sentences', () {
      // Turn 7, "Okay.", heard as "Okay 12.": one figure added, in a sentence that is not a figure sentence.
      final turns = turnsFor([(7, 'reply', 'en', 'Okay.', 16000, 15520)]);
      final r = score(callOf({'recognizer': 'qwen3-asr-flash-realtime'}, [
        row('s1', 'Okay 12.', 'en', turns.first.start, turns.first.trueEnd),
      ]), turns);
      expect([r['figure_errors'], r['figures_wrong']], [1, []]);
    });

    test('point 11: numbers compared as written, not through a double', () {
      expect(scoreUnits('9007199254740993.00'), ['9007199254740993']);
      expect(scoreUnits('9007199254740993.00'), isNot(scoreUnits('9007199254740992')));
      expect(scoreUnits('2.50 and 007'), ['2.5', 'and', '7']);
    });

    test('point 13: an HTTP body\'s errors counted over its pieces joined', () {
      int errorsOf(String text, int cut) => wireSummary([
            l(0, '>>', 'POST#1 /p {"model":"m"}'),
            l(1, '<<', 'POST#1 HTTP 400 port 5000'),
            l(2, '<<', 'POST#1 piece 1 ($cut bytes) ${text.substring(0, cut)}'),
            l(3, '<<', 'POST#1 piece 2 (${text.length - cut} bytes) ${text.substring(cut)}'),
          ])['m']!['error_events'] as int;
      for (final f in ['compatible_error.json', 'compatible_refused.json', 'dashscope_error.json',
          'tts_instructions_refused.json', 'qwen_tts_http_error.sse', 'qwen_tts_http_refused.sse']) {
        final text = fixture(f);
        if (text.contains(':HTTP_STATUS/')) {
          expect(errorsOf(text, text.indexOf(':HTTP_STATUS/')), 1, reason: '$f split before :HTTP_STATUS/');
        }
        expect(errorsOf(text, text.indexOf('"code"') + 3), 1, reason: '$f split inside "code"');
      }
      for (final f in ['qwen_tts_http.sse', 'qwen_chat_flash.sse', 'qwen_mt_lite.sse', 'qwen_mt_clauses.sse']) {
        final text = fixture(f);
        expect(errorsOf(text, text.length ~/ 2), 0, reason: f);
      }
    });

    test('point 15: a warm-up with no port: the first request sent is the unknown one, whichever answers first', () {
      final s = wireSummary([
        l(0, '<<', 'HEAD /: HTTP 404 port -'),
        l(1000, '>>', 'POST#1 /p {"model":"m"}'),
        l(1500, '>>', 'POST#2 /p {"model":"m"}'),
        l(1600, '<<', 'POST#2 HTTP 200 port 5002'),
        l(4000, '<<', 'POST#1 HTTP 200 port 5001'),
      ])['m']!;
      expect([s['on_a_new_connection'], s['on_an_unknown_connection'], s['to_headers_ms_new'],
          s['to_headers_ms_unknown']],
          [1, 1, 100, 3000]);
    });

    test('point 17: finals out of order with end_time written before begin_time', () {
      String result(int begin, int end) => '{"header":{"event":"result-generated"},"payload":{"output":{"sentence":'
          '{"end_time":$end,"text":"a","sentence_end":true,"begin_time":$begin}}}}';
      final s = wireSummary([
        l(0, '--', 'S1 connect /api-ws/v1/inference'),
        l(10, '>>', 'S1 {"header":{"action":"run-task"},"payload":{"model":"fun-asr-realtime"}}'),
        l(500, '<<', 'S1 ${result(3000, 4000)}'),
        l(600, '<<', 'S1 ${result(1000, 2000)}'),
      ]);
      expect(s['fun-asr-realtime']!['finals_out_of_order'], 1);
      // The same two finals in lines cut at 600 characters (the wire logs of runs A, B and C were written so): read
      // as far as they go. From the ready event at 0 (P1b-5, step 0, point 4: a connection with none gives no lag),
      // 500 ms in it names 4,000 (-3,500), 600 in 2,000 (-1,400).
      String cut(int begin, int end) => '{"header":{"event":"result-generated"},"payload":{"output":{"sentence":'
              '{"sentence_end":true,"end_time":$end,"begin_time":$begin,"words":['
              '${List.filled(20, '{"begin_time":$begin,"end_time":$end,"text":"word"}').join(',')}]}}}}'
          .substring(0, 600);
      final c = wireSummary([
        l(0, '--', 'S1 connect /api-ws/v1/inference'),
        l(0, '<<', 'S1 {"header":{"event":"task-started"},"payload":{}}'),
        l(10, '>>', 'S1 {"header":{"action":"run-task"},"payload":{"model":"fun-asr-realtime"}}'),
        l(500, '<<', 'S1 ${cut(3000, 4000)}'),
        l(600, '<<', 'S1 ${cut(1000, 2000)}'),
      ]);
      expect(c['fun-asr-realtime']!['finals_out_of_order'], 1);
      expect(c['fun-asr-realtime']!['server_lag_ms'], {'median': -3500, 'max': -1400});
    });

    test('point 18: a shorthand scales a lone trailing digit only; a lone unit character stays a character', () {
      expect(zhValue('1万2000'), 12000);
      expect(scoreUnits('1万2000元'), ['12000', '元']);
      expect(zhValue('三百八'), 380);
      expect(zhValue('一百五'), 150);
      expect(scoreUnits('十'), ['十']);
    });

    test('point 19: an ordinal ending in capitals is one word', () {
      expect(neededSeconds('20TH', chinese: false), 1 / 2.5);
      expect(neededSeconds('December 20TH.', chinese: false), neededSeconds('December 20th.', chinese: false));
    });

    test('point 20: a recognizer\'s connections counted at the attempt', () {
      // Attempts at 0 and 60.01 s that open at 5 and 60.02 s: one attempt in each 60 s window.
      final s = wireSummary([
        l(0, '--', 'S1 connect /api-ws/v1/inference'),
        l(5000, '--', 'S1 open'),
        l(5010, '>>', 'S1 {"header":{"action":"run-task"},"payload":{"model":"fun-asr-realtime"}}'),
        l(60010, '--', 'S2 connect /api-ws/v1/inference'),
        l(60020, '--', 'S2 open'),
        l(60030, '>>', 'S2 {"header":{"action":"run-task"},"payload":{"model":"fun-asr-realtime"}}'),
      ]);
      expect([s['fun-asr-realtime']!['requests'], s['fun-asr-realtime']!['busiest_minute']], [2, 1]);
      // An attempt whose socket never opened names no model: it is the run's one task recognizer's.
      final failed = wireSummary([
        l(0, '--', 'S1 connect /api-ws/v1/inference'),
        l(5000, '--', 'S1 open'),
        l(5010, '>>', 'S1 {"header":{"action":"run-task"},"payload":{"model":"fun-asr-realtime"}}'),
        l(60010, '--', 'S2 connect /api-ws/v1/inference'),
        l(61000, '!!', 'S2 connect failed: SocketException: reset'),
      ]);
      expect([failed['fun-asr-realtime']!['requests'], failed['fun-asr-realtime']!['busiest_minute']], [2, 1]);
    });
  });

  test('the wire: requests per model, the busiest 60 s, bodies cut, error events, audio events with no audio', () {
    String l(int t, String dir, String msg) => jsonEncode({'t_ms': t, 'dir': dir, 'msg': msg});
    final s = wireSummary([
      l(0, '>>', 'POST#1 /compatible-mode/v1/chat/completions {"model":"qwen-mt-lite","messages":[]}'),
      l(10, '>>', 'POST#2 /compatible-mode/v1/chat/completions {"model":"qwen-mt-lite"}'),
      l(500, '--', 'POST#2 body cancelled by the client after 1 pieces'),
      l(59000, '>>', 'POST#3 /compatible-mode/v1/chat/completions {"model":"qwen-mt-lite"}'),
      l(59500, '<<', 'POST#3 piece 1 (40 bytes) data: {"error":{"code":"x"}}'),
      l(61000, '>>', 'POST#4 /compatible-mode/v1/chat/completions {"model":"qwen-mt-lite"}'),
      l(70000, '--', 'S1 connect /api-ws/v1/realtime?model=qwen3-tts-flash-realtime'),
      l(70000, '<<', 'S1 {"type":"session.updated","session":{}}'), // ready (P1b-5, point 4: the lag counts from it)
      l(71000, '>>', 'S1 {"type":"input_text_buffer.commit"} (audio sent so far: 0 bytes)'),
      l(71500, '<<', 'S1 {"type":"response.audio.delta","delta":""}'),
      l(72000, '--', 'S2 connect /api-ws/v1/inference?model=fun-asr-realtime'),
      l(80000, '--', 'S3 connect /api-ws/v1/inference'),
      l(80000, '<<', 'S3 {"header":{"event":"task-started"},"payload":{}}'), // ready
      l(80500, '>>', 'S3 {"header":{"action":"run-task"},"payload":{"model":"fun-asr-realtime"}}'),
      l(85000, '<<', 'S3 {"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":1,'
          '"begin_time":1000,"end_time":3000,"text":"Hi.","sentence_end":true}}}}'),
      l(86000, '<<', 'S3 {"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":2,'
          '"begin_time":4000,"end_time":null,"text":"Wh","sentence_end":false}}}}'),
      l(88000, '<<', 'S1 {"type":"input_audio_buffer.speech_stopped","audio_end_ms":17000}'),
      l(90000, '<<', 'HEAD /: HTTP 404'),
      l(91000, '>>', 'POST#5 /compatible-mode/v1/chat/completions {"model":"qwen-mt-flash"}'),
      l(91100, '<<', 'POST#5 HTTP 200 port 5000'),
      l(92000, '>>', 'POST#6 /compatible-mode/v1/chat/completions {"model":"qwen-mt-flash"}'),
      l(92400, '<<', 'POST#6 HTTP 200 port 5001'),
      l(93000, '>>', 'POST#7 /compatible-mode/v1/chat/completions {"model":"qwen-mt-flash"}'),
      l(93120, '<<', 'POST#7 HTTP 200 port 5000'),
    ]);
    expect(s['qwen-mt-lite'], {'requests': 4, 'busiest_minute': 3, 'bodies_cancelled': 1, 'error_events': 1,
        'audio_events_without_audio': 0});
    expect(s.keys, isNot(contains('')), reason: "a task connection's model is the one its run-task names");
    expect(s['qwen3-tts-flash-realtime']!['requests'], 1, reason: 'one response asked; the connect is not one');
    expect(s['qwen3-tts-flash-realtime']!['audio_events_without_audio'], 1);
    expect(s['fun-asr-realtime']!['requests'], 2,
        reason: "a recognizer's connections, also one that names its model in run-task");
    // Fix round 1, point 22: from the connection's start (S3 ready at 80,000): 5,000 ms in, the server had 3,000 ms.
    expect(s['fun-asr-realtime']!['server_lag_ms'], {'median': 2000, 'max': 2000}, reason: 'only ended sentences');
    expect(s['qwen3-tts-flash-realtime']!['server_lag_ms'], {'median': 1000, 'max': 1000}, reason: '18,000 in, 17,000');
    // Point 13: the warm-up gave no port, so port 5000 may be its connection or a new one: unknown.
    expect(s['qwen-mt-flash'], containsPair('on_a_new_connection', 1));
    expect(s['qwen-mt-flash'], containsPair('on_an_unknown_connection', 1));
    expect(s['qwen-mt-flash'], containsPair('to_headers_ms_unknown', 100));
    expect(s['qwen-mt-flash'], containsPair('to_headers_ms_new', 400));
    expect(s['qwen-mt-flash'], containsPair('to_headers_ms_open', 120));
  });

  test('every turn counts in the medians: a turn with no sentence is over the limit', () {
    expect(spreadOf([100, 200, overLimit]), {'median': 200, 'p95': 'over', 'n': 3});
    expect(medianOf([300, 100, 200, 400]), 200, reason: 'nearest rank: the 2nd of 4');
  });
}
