// P1b-5: the tools of the chain and the long replay (`tool/join_clips.dart`, `tool/measure_chain.dart`,
// `tool/measure_long.dart`). Each expected value comes from the plan (README section 6, row P1b-5; PLAN-DETAIL, "Speed
// gate") or from a worked example counted by hand in the comment, never from the code under test.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/store/files.dart';

import '../tool/join_clips.dart';
import '../tool/measure_chain.dart';
import '../tool/measure_long.dart';
import '../tool/replay_engine.dart' show readManifest;
import 'fakes/json_map.dart';

void main() {
  group('the joined manifest', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('lt2_join_'));
    tearDown(() => dir.deleteSync(recursive: true));

    // Clip 1: 16,000 frames (speech ends at 15,520), clip 2: 8,000 (7,520); pauses 1 s and 2 s in turn, 8 s in all
    // (128,000 samples). After the 1 s lead (16,000): clip 1 at 16,000 to 32,000, 1 s (16,000); clip 2 at 48,000 to
    // 56,000, 2 s (32,000); clip 1 again at 88,000 to 104,000, 1 s; clip 2 at 120,000, ending at 128,000 exactly:
    // it fits. The next would start at 160,000: past the length.
    final clips = [
      {'turn': 7, 'file': 'a.wav', 'source': 'Okay.', 'source_language': 'en', 'reference': '好的。', 'frames': 16000,
        'speech_end_frame': 15520},
      {'turn': 8, 'file': 'b.wav', 'source': '好的。', 'source_language': 'zh', 'reference': 'Okay.', 'frames': 8000,
        'speech_end_frame': 7520},
    ];

    test('turns in order and again from the first, each pause from the list in turn, while a whole clip fits', () {
      final j = joinTurns(clips, const [1000, 2000], 8000);
      expect(j.map((t) => (t['turn'], t['clip_turn'], t['start_sample'], t['pause_after_ms'])),
          [(1, 7, 16000, 1000), (2, 8, 48000, 2000), (3, 7, 88000, 1000), (4, 8, 120000, 2000)]);
      expect(() => joinTurns(clips, const [120001], 8000), throwsFormatException,
          reason: 'a pause is 2 minutes at most');
    });

    test('the replay joins the joined manifest at the same places', () {
      for (final (name, frames) in [('a.wav', 16000), ('b.wav', 8000)]) {
        File(joinPath(dir.path, name)).writeAsBytesSync(wavBytes(Uint8List(frames * 2), 16000));
      }
      final joined = File(joinPath(dir.path, 'j.json'))
        ..writeAsStringSync(jsonEncode({'turns': joinTurns(clips, const [1000, 2000], 8000)}));
      final (:pcm, :script) = readManifest(joined, pausesMs: const [1000, 2000]);
      // Each speech end is the turn's start and its clip's speech end: 31,520, 55,520, 103,520, 127,520.
      expect(script.map((l) => l.speechEnd), [31520, 55520, 103520, 127520]);
      expect(pcm.length ~/ 2, 128000 + 32000, reason: 'the last pause, 2 s, follows the last clip');
    });
  });

  group('the speed gate with the VPN allowance', () {
    test("the run's round trip: the trips over the opening request's connection, before and after together", () {
      const before = 'open: 1901 ms, HTTP 404, local port 5000\n'
          'trip 1: 400 ms, HTTP 404, local port 5000\n'
          'trip 2: 380 ms, HTTP 404, local port 5000\n'
          'trip 3: 900 ms, HTTP 404, local port 5001\n'
          'trip 4: 420 ms, HTTP 404, local port 5000\n';
      const after = 'open: 2042 ms, HTTP 404, local port 6000\n'
          'trip 1: 410 ms, HTTP 404, local port 6000\n'
          'trip 2: 390 ms, HTTP 404, local port 6000\n';
      expect(tripsOf(before), [400, 380, 420], reason: 'trip 3 went over another connection');
      // 380, 390, 400, 410, 420: the 3rd of 5 by nearest rank.
      expect(roundTripOf([...tripsOf(before), ...tripsOf(after)]), 400);
    });

    test('two round trips for the text, three for the voice; a value on its limit is within', () {
      // A round trip of 400 ms: the text within 1,800 and 2,600 ms, the voice within 2,800 and 3,700 ms.
      final inside = gateOf({
        'translation_ms': {'median': 1800, 'p95': 2600, 'n': 36},
        'first_audio_mixer_ms': {'median': 2800, 'p95': 3700, 'n': 36},
      }, 400);
      expect([(inside['translated_text'] as JsonMap)['limit_median'],
          (inside['translated_text'] as JsonMap)['limit_p95'],
          (inside['voice_start'] as JsonMap)['limit_median'], (inside['voice_start'] as JsonMap)['limit_p95']],
          [1800, 2600, 2800, 3700]);
      expect(inside['inside'], isTrue);
      final over = gateOf({
        'translation_ms': {'median': 900, 'p95': 'over', 'n': 36},
        'first_audio_mixer_ms': {'median': 2801, 'p95': 3000, 'n': 36},
      }, 400);
      expect([(over['translated_text'] as JsonMap)['inside'], (over['voice_start'] as JsonMap)['inside'],
          over['inside']],
          [false, false, false], reason: 'a sentence over the limit at the p95; the voice 1 ms over at the median');
    });
  });

  group('the long replay', () {
    test('positions: start and end within 200 ms of the clip alone, moved by the clip\'s place', () {
      // Clip 7 alone: one row 480 to 16,000 samples from its start. Here turn 40 repeats it at 1,000,000 and its row
      // runs 1,002,080 to 1,020,000: 1,600 samples (100 ms) late at the start, 4,000 (250 ms) at the end: wrong. Clip
      // 8 alone: 320 to 7,520; turn 41 at 2,000,000 with 2,003,520 to 2,007,520: 3,200 samples (200 ms) at the start,
      // on the limit: right. Clip 31 alone gave two rows, turn 42 one: by its outer span (fix round 1, decision 3),
      // 0 to 52,000 against 0 to 52,000: right, its inner boundary not checked. (Before fix round 1, in ms and with no
      // position right for turn 42.)
      final alone = {7: [(480, 16000)], 8: [(320, 7520)], 31: [(0, 30000), (31000, 52000)]};
      final long = {40: [(2080, 20000)], 41: [(3520, 7520)], 42: [(0, 52000)]};
      final p = positions(long, {40: 7, 41: 8, 42: 31}, alone);
      expect(p, {
        40: (start: 1600, end: 4000, rows: 1, alone: 1, overlap: false),
        41: (start: 3200, end: 0, rows: 1, alone: 1, overlap: false),
        42: (start: 0, end: 0, rows: 1, alone: 2, overlap: false),
      });
      expect([for (final n in [40, 41, 42]) positionRight([p[n]])], [false, true, true]);
      expect(positionRight([p[40], (start: 0, end: 160, rows: 1, alone: 1, overlap: false)]), isTrue,
          reason: 'within 200 ms of the other hearing alone');
      final turns = joinedTurnsOf({
        'turns': [
          {'turn': 40, 'clip_turn': 7, 'kind': 'reply', 'source_language': 'en', 'source': 'Okay.', 'reference': 'x',
            'start_sample': 1000000, 'frames': 16480, 'speech_end_frame': 16000},
        ],
      });
      expect(relativeRows([
        {'id': 's1', 'start_sample': 1002080, 'end_sample': 1020000},
      ], turns.turns), {40: [(2080, 20000)]});
      expect(turns.clipOf, {40: 7});
    });

    test('a duplicate card is a row whose audio overlaps another row\'s; rows that only touch are not', () {
      expect(overlapping([
        {'id': 's1', 'start_sample': 0, 'end_sample': 1000},
        {'id': 's2', 'start_sample': 900, 'end_sample': 2000},
        {'id': 's3', 'start_sample': 2000, 'end_sample': 3000},
      ]), [('s1', 's2')]);
    });

    test('sockets: the close, who closed, and how long the line was idle; a completion repeated per item', () {
      String l(int t, String dir, String msg) => jsonEncode({'t_ms': t, 'dir': dir, 'msg': msg});
      final lines = [
        l(0, '--', 'S1 connect /api-ws/v1/realtime?model=qwen3-asr-flash-realtime'),
        l(1000, '<<', 'S1 {"type":"conversation.item.input_audio_transcription.completed","item_id":"A"}'),
        l(5000, '<<', 'S1 {"type":"conversation.item.input_audio_transcription.completed","item_id":"A"}'),
        l(5500, '<<', 'S1 {"type":"conversation.item.input_audio_transcription.completed","item_id":"B"}'),
        l(65500, '--', 'S1 closed: code 1000 idle'),
        l(65502, '--', 'S1 client closes (audio sent: 0 bytes)'), // the adapter's onDone (point 10)
        l(70000, '--', 'S2 connect /api-ws/v1/realtime?model=qwen3-asr-flash-realtime'),
        l(71000, '<<', 'S2 {"type":"conversation.item.input_audio_transcription.completed","item_id":"B"}'),
      ];
      // S1's last message at 5,500 ms, closed by the server at 65,500: idle 60,000 ms; the client's close after it
      // does not overwrite it (fix round 1, point 10). S2 still open.
      expect(socketsOf(lines), [
        {'socket': 'S1', 'model': 'qwen3-asr-flash-realtime', 'connect_ms': 0, 'closed_ms': 65500, 'by': 'server',
          'close': 'closed: code 1000 idle', 'idle_ms': 60000},
        {'socket': 'S2', 'model': 'qwen3-asr-flash-realtime', 'connect_ms': 70000},
      ]);
      expect(repeatedCompletions(lines), 1, reason: 'item A twice on S1; B once on S1 and once on S2');
    });

    // The CLI's --run and --alone name run folders as run_chain.sh writes them (its first use passed one and found
    // no journal: it read the folders inside the one named).
    test('the journal of a run folder: its one session_*.jsonl, not the wire log; none is an error', () {
      final dir = Directory.systemTemp.createTempSync('lt2_run_');
      addTearDown(() => dir.deleteSync(recursive: true));
      for (final name in ['wire.jsonl', 'session_2026-12-08_021039_334.jsonl', 'session_2026-12-08_021039_334.md']) {
        File('${dir.path}/$name').writeAsStringSync('{}');
      }
      Directory('${dir.path}/session_2026-12-08_021039_334_audio').createSync();
      expect(journalIn(dir).uri.pathSegments.last, 'session_2026-12-08_021039_334.jsonl');
      final empty = Directory('${dir.path}/session_2026-12-08_021039_334_audio');
      expect(() => journalIn(empty), throwsFormatException);
    });
  });
}
