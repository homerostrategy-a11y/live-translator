// P4a: the fixes of the check of tool/compare.dart and tool/rehear.dart (reviews p4a-check, points 1 to 20), each on
// the case a reviewer gave. Every text is invented.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/store/journal.dart';

import '../tool/compare.dart' as tool;
import '../tool/compare_hearings.dart';
import '../tool/compare_lost.dart';
import '../tool/compare_stats.dart';
import '../tool/compare_table.dart';
import '../tool/compare_v1.dart';
import '../tool/compare_v2.dart';
import '../tool/rehear.dart' as rehear;
import '../tool/replay.dart' as replay_tool;
import '../tool/replay_engine.dart' show overLimit;
import 'fakes/json_map.dart';

const String dir = 'test/fixtures/compare';

/// A fake non-realtime recognizer that hears [text] with both pins and counts its calls.
class EchoRehearer implements Rehearer {
  EchoRehearer(this.text);

  final String text;
  int calls = 0;

  @override
  Future<String> rehear(Uint8List pcm16, {required Lang pinned}) async {
    calls++;
    return text;
  }
}

/// A fake non-realtime recognizer that hears [zh] with the Mandarin pin and [en] with the English pin.
class PinRehearer implements Rehearer {
  PinRehearer(this.zh, this.en);

  final String zh, en;

  @override
  Future<String> rehear(Uint8List pcm16, {required Lang pinned}) async => pinned == Lang.zh ? zh : en;
}

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('compare_fixes_'));
  tearDown(() => tmp.deleteSync(recursive: true));

  File write(String name, List<Object> rows) =>
      File('${tmp.path}/$name')..writeAsStringSync('${rows.map((r) => r is String ? r : jsonEncode(r)).join('\n')}\n');

  // A v2 journal: its start (naming a recognizer for a replay), sentences and the end.
  Map<String, Object?> start(String session, {String? recognizer}) => {
    'type': 'session_start',
    'session': session,
    'mode': 'live',
    'started_at': '2026-12-06T10:00:00.000',
    'recording': '$session.wav',
    'models': ?(recognizer == null ? null : {'recognizer': recognizer}),
  };
  List<Map<String, Object?>> said(String id, String lang, String text, int a, int b) => [
    {'type': 'sentence', 'id': id, 'lang': lang, 'heard_text': text, 'start_sample': a, 'end_sample': b},
    {'type': 'sentence_update', 'id': id, 'first_text_ms': 400, 'first_audio_mixer_ms': 1200, 'state': 'played'},
  ];
  const end = {'type': 'session_end', 'duration_ms': 300000};
  List<String> lines(String out) => out.split('\n').map((l) => l.trimRight()).toList();

  // A v1 journal.
  CallTable v1Of(List<Object> rows) => readV1(write('v1.jsonl', rows));
  const v1Start = {'type': 'session_start', 'started_at': '2026-12-04T10:00:00.000'};
  Map<String, Object?> open(String dir, String time, [String reason = 'start']) => {
    'type': 'trace',
    'timestamp': '2026-12-04T10:00:$time',
    'direction': dir,
    'event': 'connection',
    'reason': reason,
  };
  Map<String, Object?> turn(String id, String dir, String text, {String time = '01.000', int? at, bool voice = true}) =>
      {
        'id': id,
        'timestamp': '2026-12-04T10:00:$time',
        'direction': dir,
        'audio_start_ms': ?at,
        'source_text': text,
        'translated_text': 'x',
        'first_text_ms': 100,
        'first_audio_mixer_ms': ?(voice ? 300 : null),
      };

  group('1: a count is a number only when every sentence it depends on was settled', () {
    test('one replay and no second hearing: wrong direction and lost speech are "not available", never 0', () {
      final cross = tool.compare(['--v2', '$dir/v2_cross1.jsonl', '--replay', '$dir/v2_cross1_replay_1.jsonl']);
      expect(lines(cross), contains('Wrong direction | not available | 5 saved | not available'));
      final lost = tool.compare(['--v2', '$dir/v2_lost.jsonl', '--replay', '$dir/v2_lost_replay_a.jsonl']);
      expect(lines(lost), contains('Lost speech | not available | not available | not available'));
      // So it stays out of the app's total and the chance test.
      final both = tool.compare([
        '--v1',
        '$dir/v1_call_a.jsonl',
        '--v2',
        '$dir/v2_cross1.jsonl',
        '--replay',
        '$dir/v2_cross1_replay_1.jsonl',
      ]);
      expect(lines(both), containsAll(['Wrong direction | not available', 'Five counts in all | not available']));
    });

    test('a hearing file whose entries all failed, or name no sentence of the journal, settles nothing', () {
      for (final entries in [
        [
          for (var i = 1; i <= 5; i++) {'id': 's$i', 'start_sample': 0, 'end_sample': 1, 'error': 'no answer'},
        ],
        [
          {'id': 's99', 'start_sample': 0, 'end_sample': 1, 'zh': '我们走吧', 'en': '我们走吧'},
        ],
      ]) {
        final heard = File('${tmp.path}/heard_${entries.length}.json')
          ..writeAsStringSync(
            jsonEncode({
              'call': 'v2_cross1.jsonl',
              'recording': 'v2_cross1.wav',
              'recognizer': rehear.liveRecognizer,
              'sentences': entries,
            }),
          );
        final out = lines(tool.compare(['--v2', '$dir/v2_cross1.jsonl', '--rehear', heard.path]));
        expect(out, contains('Wrong direction | not available | 5 saved | not available'));
        expect(out, contains('Cards for a sound that was not speech | not available | 5 saved | not available'));
      }
    });
  });

  test('2: utterances are joined per side, whatever the other side said in between; lost places too', () {
    Row s(String id, String lang, int a, int b) => {'id': id, 'lang': lang, 'start_sample': a, 'end_sample': b};
    // Codex: English 0-16,000, Mandarin 8,000-20,000, English 22,000-36,000: the English pause is 6,000 samples.
    final u = utterancesOf([s('a', 'en', 0, 16000), s('b', 'zh', 8000, 20000), s('c', 'en', 22000, 36000)]);
    expect([for (final x in u) x.sentences.map((s) => s['id']).join()], ['ac', 'b']);
    // Antigravity: s1 en 0-32,000, s2 zh 16,000-24,000, s3 en 35,200-64,000 (a pause of 3,200).
    expect(utterancesOf([s('1', 'en', 0, 32000), s('2', 'zh', 16000, 24000), s('3', 'en', 35200, 64000)]).length, 2);
    expect(lostUtterances([LostPlace(0, 16000, 'en'), LostPlace(8000, 20000, 'zh'), LostPlace(22000, 36000, 'en')]), 2);
  });

  group('3: echo drops in the last second of the window', () {
    // s1 and s2 are kept; at 130,000 and 200,000 the app dropped as its own echo speech that began after its voice
    // ended. The two replays dropped it as well, so no replay sentence lies there.
    final call = [
      start('echo_call'),
      ...said('s1', 'en', 'Is the room still free?', 16000, 48000),
      ...said('s2', 'zh', '还有一间房。', 96000, 128000),
      {
        'type': 'trace',
        'event': 'ignored',
        'reason': 'echo',
        'heard_text': '好的我们走吧',
        'start_sample': 130000,
        'end_sample': 140000,
        'speech_start_mono_ms': 8700,
        'voice_end_mono_ms': 8500,
      },
      {
        'type': 'trace',
        'event': 'ignored',
        'reason': 'echo',
        'heard_text': 'Is it far from here?',
        'start_sample': 200000,
        'end_sample': 230000,
        'speech_start_mono_ms': 9100,
        'voice_end_mono_ms': 8500,
      },
      end,
    ];
    List<String> args(List<String> more) {
      final c = write('echo_call.jsonl', call);
      final replays = [
        for (final r in ['a', 'b'])
          write('echo_replay_$r.jsonl', [
            start('echo_replay_$r', recognizer: 'fixture-recognizer-$r'),
            ...said('s1', 'en', 'Is the room still free?', 16000, 48000),
            ...said('s2', 'zh', '还有一间房。', 96000, 128000),
          ]),
      ];
      return [
        '--v2',
        c.path,
        for (final r in replays) ...['--replay', r.path],
        ...more,
      ];
    }

    const toCheck = 'Echo drop in the last second of the window, to check against the recording: samples';
    const notAvailable = 'Lost speech | not available | not available | not available';
    test('every one is listed to check against the recording, with or without replays', () {
      final out = lines(tool.compare(args([])));
      expect(out, containsAll(['$toCheck 130000 to 140000', '$toCheck 200000 to 230000']));
      // Second round, point 1: two drops wait for the check, so lost speech is not available (it was 0).
      expect(out, contains(notAvailable));
      final alone = lines(tool.compare(['--v2', write('echo_call.jsonl', call).path]));
      expect(alone, containsAll(['$toCheck 130000 to 140000', '$toCheck 200000 to 230000']));
    });

    test('--echo-person names the ones the check found to be a person: lost speech, by the rule of lost places', () {
      // Second round, point 1: the other drop is named too (the app's own voice), or the count is not available.
      var out = lines(tool.compare(args(['--echo-person', '200000', '--echo-own', '130000'])));
      expect(out, contains('Lost speech | 1 | 2 saved + 1 lost = 3 | 33.3 per 100'));
      expect(out, contains('Lost: samples 200000 to 230000, a whole utterance'));
      out = lines(tool.compare(args(['--echo-person', '200000', '--echo-person', '130000'])));
      expect(out, contains('Lost speech | 2 | 2 saved + 1 lost = 3 | 66.7 per 100'));
      expect(out, contains('Lost: samples 130000 to 140000, inside the utterance of s2'));
      expect(() => tool.compare(args(['--echo-person', '12345'])), throwsFormatException);
    });

    test('second round, point 1: until every late drop was checked, lost speech is not available', () {
      // Codex: a call with two unchecked drops printed 0, which met the gate before anyone had heard them.
      var out = lines(tool.compare(args([])));
      expect(out, contains(notAvailable));
      expect(
        out,
        contains(
          'Lost speech: not available: 2 echo drops in the last second of the window wait for the check by ear '
          '(--echo-person or --echo-own).',
        ),
      );
      out = lines(tool.compare(args(['--echo-own', '130000'])));
      expect(out, contains(notAvailable));
      expect(out, contains(contains('1 echo drop in the last second of the window waits for the check')));
      out = lines(tool.compare(args(['--echo-own', '130000', '--echo-own', '200000'])));
      expect(out, contains('Lost speech | 0 | 2 saved + 0 lost = 2 | 0.0 per 100'));
      expect(
        out,
        contains(
            "Echo drop in the last second of the window, the app's own voice by the check: samples 200000 to 230000"),
      );
      // A sample named by both options, or naming no late drop, is an error.
      expect(() => tool.compare(args(['--echo-own', '130000', '--echo-person', '130000'])), throwsFormatException);
      expect(() => tool.compare(args(['--echo-own', '12345'])), throwsFormatException);
      // The scripted call's count needs no check.
      final script = File('${tmp.path}/echo_script.txt')..writeAsStringSync('Is the room still free?\n还有一间房。\n');
      out = lines(tool.compare(args(['--script', script.path])));
      expect(out, contains('Lost speech | 0 | 2 saved + 0 lost = 2 | 0.0 per 100'));
    });
  });

  test("4: v1's call length is the latest time minus the earliest, whatever the order of the rows", () {
    // Codex and Antigravity: call B cut after row 11 ends on a turn_update that repeats the turn's start time.
    final rows = File('$dir/v1_call_b.jsonl').readAsLinesSync().take(11).toList();
    expect(v1Of(rows).durationMs, 20397);
    // Without a session_start: a voice_request at 12.802, then the turn it belongs to, stamped 11.227.
    final t = v1Of([
      {'type': 'trace', 'timestamp': '2026-12-04T10:00:12.802', 'direction': 'en_to_zh', 'event': 'voice_request'},
      turn('t_1', 'en_to_zh', 'Hello there', time: '11.227'),
    ]);
    expect(t.durationMs, 1575);
  });

  test('5: a reply v1 threw away as a duplicate is not lost speech; it is still a reply thrown away', () {
    final t = v1Of([
      v1Start,
      open('en_to_zh', '00.010'),
      turn('t_1', 'en_to_zh', 'Hello there', at: 1000),
      {
        'type': 'dropped_reply',
        'timestamp': '2026-12-04T10:00:02.000',
        'entry_id': 't_2',
        'direction': 'en_to_zh',
        'reason': 'duplicate',
        'heard_text': 'Hello there',
      },
    ]);
    expect((t.saved, t.lost, t.events[Fault.lost]), (1, 0, 0));
    expect(t.also, contains('Also: replies thrown away 1 (duplicate 1)'));
  });

  test('6: the script matcher uses each saved word once: two scripted "Yes" and one saved "Yes" lose one', () {
    Row row(String text, int at) => {'heard_text': text, 'start_sample': at};
    expect(scriptWithoutRow(['Yes.', 'Yes.'], [row('Yes.', 0)]), [(2, 'Yes.')]);
    expect(scriptWithoutRow(['Yes.', 'Yes.'], [row('Yes. Yes.', 0)]), isEmpty, reason: 'said twice in one row');
    expect(
      scriptWithoutRow(['Good morning.', 'How are you?'], [row('Good morning, how are you?', 0)]),
      isEmpty,
      reason: 'two sentences may still share one row',
    );
  });

  test('7: with no replay given, every sentence of the call is listed for the second hearing', () {
    final need = '${tmp.path}/need.json';
    tool.compare(['--v2', '$dir/v2_cross1.jsonl', '--rehear-list', need]);
    final listed = jsonDecode(File(need).readAsStringSync()) as JsonMap;
    expect([for (final p in listed['sentences'] as List<Object?>) (p as JsonMap)['id']],
        ['s1', 's2', 's3', 's4', 's5']);
    expect(listed['call'], 'v2_cross1.jsonl');
  });

  test('8: a sentence counts as green only when its row says the green mark was shown', () {
    // Codex: a red-only build, a matching amount with roles not needed, shows no green.
    const same = {
      'verdict': 'same',
      'heard': ['800 CNY'],
      'translated': ['800 CNY'],
      'roles_needed': false,
    };
    expect(isGreen(same), isFalse);
    expect(isGreen({...same, 'mark': 'green'}), isTrue);
    final call = write('figures.jsonl', [
      start('figures'),
      ...said('s1', 'zh', '一共是八百元。', 16000, 48000),
      {'type': 'sentence_update', 'id': 's1', 'figures': same},
      end,
    ]);
    expect(readV2(call).greens, isEmpty);
  });

  test('9: neither tool writes over a file that exists, an input least of all', () async {
    final journal = File('${tmp.path}/v2_cross1.jsonl')
      ..writeAsBytesSync(File('$dir/v2_cross1.jsonl').readAsBytesSync());
    final before = journal.readAsBytesSync();
    expect(
      () => tool.compare(['--v2', journal.path, '--rehear-list', journal.path]),
      throwsA(isFormatException.having((e) => e.message, 'message', contains(journal.path))),
    );
    expect(journal.readAsBytesSync(), before);
    final wav = File('${tmp.path}/call.wav')..writeAsBytesSync(wavBytes(Uint8List(32000), 16000));
    final list = write('list.json', [
      {'call': 'x', 'sentences': []},
    ]);
    final pcm = wav.readAsBytesSync();
    expect(
      () => rehear.parseArgs(['--wav', wav.path, '--list', list.path, '--out', wav.path]),
      throwsA(isFormatException.having((e) => e.message, 'message', contains(wav.path))),
    );
    expect(wav.readAsBytesSync(), pcm);
  });

  test('10: the chance test is exact: 0 of 3 against 3 of 3 is exactly 1 in 20, and the rule is "less than"', () {
    expect(fisherWorseExact(v2Faulty: 3, v2Total: 3, v1Faulty: 0, v1Total: 3), (BigInt.one, BigInt.from(20)));
    CallTable side(String app, int faulty, int total) => CallTable(app, 'x')
      ..saved = total
      ..durationMs = 60000
      ..events.updateAll((f, _) => f == Fault.wrongDirection ? faulty : 0);
    expect(
      chanceTable(side('v1', 0, 3), side('v2', 3, 3)),
      contains('Wrong direction | v1 0 of 3 | v2 3 of 3 | p 0.0500 | not worse'),
    );
  });

  group('11: where the hearings come from', () {
    const r1 = '$dir/v2_cross1_replay_1.jsonl';
    test('one replay given twice, or two naming one recognizer, or none, or the call\'s own, is refused', () {
      // Codex: the v2_cross1 replay given twice confirmed 3 wrong directions from one recognizer.
      expect(
        () => tool.compare(['--v2', '$dir/v2_cross1.jsonl', '--replay', r1, '--replay', r1]),
        throwsFormatException,
      );
      final rows = File(r1).readAsLinesSync();
      Map<String, Object?> head(Map<String, Object?> change) => {
        ...jsonDecode(rows.first) as Map<String, Object?>,
        ...change,
      };
      // Second round, point 10: two different paths (and sessions) whose journals name one recognizer.
      final twin = write('twin.jsonl', [
        head({'session': 'twin'}),
        ...rows.skip(1),
      ]);
      expect(
        () => tool.compare(['--v2', '$dir/v2_cross1.jsonl', '--replay', r1, '--replay', twin.path]),
        throwsA(isFormatException.having((e) => e.message, 'message', contains('fixture-recognizer-1'))),
      );
      final none = write('none.jsonl', [
        head({'models': null}),
        ...rows.skip(1),
      ]);
      expect(() => tool.compare(['--v2', '$dir/v2_cross1.jsonl', '--replay', none.path]), throwsFormatException);
      // The pass on medium findings, point 2: the call names the recording the replay names, so only the guard on
      // the call's own recognizer can refuse it.
      final own = write('own.jsonl', [
        head({'recording': 'v2_cross1.wav', 'replay_of': null}),
        ...File('$dir/v2_cross1.jsonl').readAsLinesSync().skip(1),
      ]);
      expect(
        () => tool.compare(['--v2', own.path, '--replay', r1]),
        throwsA(isFormatException.having((e) => e.message, 'message',
            contains("call's own recognizer, fixture-recog"))),
      );
    });
    test('a hearing file made from another call or recording is refused', () {
      // Codex: v2_join given v2_cross1's pinned file marked s5 wrong.
      expect(
        () => tool.compare(['--v2', '$dir/v2_join.jsonl', '--rehear', '$dir/v2_cross1_rehear.json']),
        throwsFormatException,
      );
      // Second round, point 10: the call's name alone differs, the recording's name alone differs, both are right.
      final heard = jsonDecode(File('$dir/v2_cross1_rehear.json').readAsStringSync()) as Map<String, Object?>;
      File variant(String name, Map<String, Object?> change) =>
          File('${tmp.path}/$name.json')..writeAsStringSync(jsonEncode({...heard, ...change}));
      List<String> args(File f) => ['--v2', '$dir/v2_cross1.jsonl', '--rehear', f.path];
      expect(() => tool.compare(args(variant('call', {'call': 'v2_join.jsonl'}))), throwsFormatException);
      expect(() => tool.compare(args(variant('recording', {'recording': 'v2_join.wav'}))), throwsFormatException);
      expect(lines(tool.compare(args(variant('right', {})))), contains('Wrong direction: s2, s5'));
    });
  });

  test('12: figures that two recognizers heard differently are listed, by the app\'s own figure reader', () {
    final call = write('fig.jsonl', [
      start('fig'),
      ...said('s1', 'en', 'The bus comes in fifteen minutes.', 16000, 48000),
      end,
    ]);
    final replays = [
      for (final r in ['a', 'b'])
        write('fig_replay_$r.jsonl', [
          start('fig_replay_$r', recognizer: 'fixture-recognizer-$r'),
          ...said('s1', 'en', 'The bus comes in fifty minutes.', 16000, 48000),
        ]),
    ];
    final t = readV2(call, inputs: V2Inputs(replays: replays));
    expect(
      t.also,
      contains('Also: figures heard differently: s1 (call 15 min; fig_replay_a 50 min; fig_replay_b 50 min)'),
    );
  });

  test('13 and 14: a journal that ends in a crash counts its last sentence over the limit, by the one rule', () {
    // Codex: v2_restart ended at row 10; s2 has neither latency nor a Stop mark.
    final cut = write('crash.jsonl', File('$dir/v2_restart.jsonl').readAsLinesSync().take(10).toList());
    final t = readV2(cut), call = CallRecord.read(cut);
    expect(latencySpread(t.text), (median: 400, p95: overLimit));
    expect(latencySpread(t.voice), (median: 1200, p95: overLimit));
    expect(latencySpread(t.text), replay_tool.spread(call, 'first_text_ms'));
    expect(latencySpread(t.voice), replay_tool.spread(call, 'first_audio_mixer_ms'));
  });

  test('15: a second hearing that names no language (digits only, or a tie) claims none and settles nothing', () {
    expect(SecondHearing('s', 0, 1, '500', '500').claim, (speech: true, lang: null));
    expect(SecondHearing('s', 0, 1, '五百', '500').claim, (speech: true, lang: null));
    expect(SecondHearing('s', 0, 1, '好 ok', '好 ok').claim, (speech: true, lang: null));
    final call = write('digits.jsonl', [start('digits'), ...said('s1', 'zh', '一共五百块。', 16000, 48000), end]);
    final heard = File('${tmp.path}/heard.json')
      ..writeAsStringSync(
        jsonEncode({
          'call': 'digits.jsonl',
          'recording': 'digits.wav',
          'recognizer': rehear.liveRecognizer,
          'sentences': [
            {'id': 's1', 'start_sample': 16000, 'end_sample': 48000, 'zh': '500', 'en': '500'},
          ],
        }),
      );
    final out = lines(tool.compare(['--v2', call.path, '--rehear', heard.path]));
    expect(out, contains('Wrong direction | not available | 1 saved | not available'));
    expect(out, contains('Not settled, wrong direction (the second hearing names no language): s1'));
    expect(out, contains('Cards for a sound that was not speech | 0 | 1 saved | 0.0 per 100'));
  });

  test('16: a listed sentence beyond the end of a short recording is an error, never "nothing heard"', () async {
    final pcm = Uint8List(10 * 16000 * 2); // 10 s
    final fake = EchoRehearer('');
    final heard = await rehear.rehearAll(pcm, [
      {'id': 's1', 'start_sample': 16000, 'end_sample': 48000},
      {'id': 's2', 'start_sample': 170000, 'end_sample': 200000}, // starts past the end (160,000)
    ], fake);
    expect(fake.calls, 2, reason: 's1 only, with both pins');
    expect(heard.last.containsKey('zh') || heard.last.containsKey('en'), isFalse);
    expect(heard.last['error'], contains('not inside the recording'));
  });

  // Item 5 of the P1b-2/3 fix round: the adapter now gives a blank transcript as '' (no speech, for the app). Here a
  // blank answer of either pin is still no hearing, never "nothing heard".
  test('16b: a blank answer of either pin is written as an error, never as "nothing heard"', () async {
    final pcm = Uint8List(10 * 16000 * 2);
    for (final text in ['', '  ']) {
      final heard = await rehear.rehearAll(pcm, [
        {'id': 's1', 'start_sample': 16000, 'end_sample': 48000},
      ], EchoRehearer(text));
      expect(heard.single.keys.toSet(), {'id', 'start_sample', 'end_sample', 'error'}, reason: jsonEncode(text));
    }
  });

  // Codex BROKEN 6 and Antigravity BROKEN 3 of the diff check of fix round 1: one pin blank and the other not, each
  // way round. Either blank alone makes the place no hearing.
  test('16c: a blank answer of one pin alone, Mandarin or English, is written as an error', () async {
    final pcm = Uint8List(10 * 16000 * 2);
    for (final (zh, en) in [('', 'Hello.'), ('你好。', ''), (' ', 'Hello.'), ('你好。', ' \n')]) {
      final heard = await rehear.rehearAll(pcm, [
        {'id': 's1', 'start_sample': 16000, 'end_sample': 48000},
      ], PinRehearer(zh, en));
      expect(heard.single.keys.toSet(), {'id', 'start_sample', 'end_sample', 'error'}, reason: jsonEncode([zh, en]));
    }
  });

  test('17: a v2 sentence outside the pair counts once, as not speech, not also as a wrong direction', () {
    final call = write('thai.jsonl', [
      start('thai'),
      ...said('s1', 'zh', 'สวัสดีครับ', 16000, 48000),
      ...said('s2', 'en', 'Hello there.', 96000, 128000),
      end,
    ]);
    final replays = [
      for (final r in ['a', 'b'])
        write('thai_replay_$r.jsonl', [
          start('thai_replay_$r', recognizer: 'fixture-recognizer-$r'),
          ...said('s1', 'en', 'Sawasdee krub.', 16000, 48000),
          ...said('s2', 'en', 'Hello there.', 96000, 128000),
        ]),
    ];
    final t = readV2(call, inputs: V2Inputs(replays: replays));
    expect((t.events[Fault.notSpeech], t.events[Fault.wrongDirection]), (1, 0));
  });

  test('18: v1 duplicates after one connection opened alone cannot be seen, and the table says so', () {
    // Antigravity: the two connections opened 2 s apart; t_1 and t_2 are one speech on two clocks.
    final t = v1Of([
      v1Start,
      open('en_to_zh', '00.000'),
      open('zh_to_en', '02.000'),
      turn('t_1', 'en_to_zh', 'Where is the station', time: '10.500', at: 10000),
      turn('t_2', 'zh_to_en', '火车站在哪里', time: '10.600', at: 8000),
    ]);
    expect(t.events[Fault.duplicate], 0);
    // Second round, point 3: these are the two first opens, which never give the restart note, however far apart.
    // The pass on medium findings, point 9: two first opens 2 s apart give one other note, which is no restart.
    expect(t.notes, [
      'Duplicates across the two connections cannot be seen on this call: en_to_zh first opened at 10:00:00.000 and '
          'zh_to_en at 10:00:02.000, so their audio clocks started apart.',
    ]);
    // Codex: both open at the start; en_to_zh saves a turn at 9.9 s, zh_to_en reopens alone at 10 s and saves the
    // repeat at 10.1 s. The note is given.
    final codex = v1Of([
      v1Start,
      open('en_to_zh', '00.000'),
      open('zh_to_en', '00.010'),
      turn('t_1', 'en_to_zh', 'Where is the station', time: '09.900', at: 9000),
      open('zh_to_en', '10.000', 'restart: connection closed (1002)'),
      turn('t_2', 'zh_to_en', '火车站在哪里', time: '10.100', at: 3000),
    ]);
    expect(
      codex.notes,
      [startsWith('Duplicates across a one-connection restart cannot be seen: zh_to_en opened alone at 10:00:10.000')],
    );
    // Two first opens two seconds apart and nothing else: no note.
    expect(v1Of([v1Start, open('en_to_zh', '00.000'), open('zh_to_en', '02.000')]).notes, isEmpty);
    // Both connections opened together: no such note.
    final together = v1Of([
      v1Start,
      open('en_to_zh', '00.000'),
      open('zh_to_en', '00.010'),
      turn('t_1', 'en_to_zh', 'Where is the station', time: '10.500', at: 10000),
    ]);
    expect(together.notes, isEmpty);
  });

  group("19: v1's fold does what v1's History does", () {
    test('an update that comes before its turn is lost: the turn row replaces it', () {
      final t = v1Of([
        v1Start,
        {'type': 'turn_update', 'id': 't_1', 'first_audio_mixer_ms': 500},
        turn('t_1', 'en_to_zh', 'Hello', voice: false),
      ]);
      expect((t.saved, t.events[Fault.noVoice]), (1, 1));
    });
    test('an update with no turn becomes a turn', () {
      expect(
        v1Of([
          v1Start,
          {'type': 'turn_update', 'id': 't_1', 'first_audio_mixer_ms': 500},
        ]).saved,
        1,
      );
    });
    test('a turn marked simulated is left out, as History leaves it out', () {
      expect(
        v1Of([
          v1Start,
          {...turn('t_1', 'en_to_zh', 'Hello'), 'simulated': true},
          turn('t_2', 'en_to_zh', 'Hi'),
        ]).saved,
        1,
      );
    });
  });

  group('20: rules that had no test', () {
    test('(a) a dropped_reply that names a saved turn removes it; one that names none removes nothing', () {
      final t = v1Of([
        v1Start,
        turn('t_1', 'en_to_zh', 'Hello'),
        turn('t_2', 'en_to_zh', 'Hello again'),
        {'type': 'dropped_reply', 'entry_id': 't_2', 'reason': 'language', 'heard_text': '你好'},
        {'type': 'dropped_reply', 'entry_id': 't_3', 'reason': 'language', 'heard_text': '你好'},
        turn('t_3', 'en_to_zh', 'See you'),
      ]);
      expect(t.saved, 2);
    });
    test('(b) a turn_update with direction and timestamp replaces its turn; another merges into it', () {
      final t = v1Of([
        v1Start,
        turn('t_1', 'en_to_zh', 'Hello'),
        turn('t_2', 'en_to_zh', 'Hello again'),
        {'type': 'turn_update', ...turn('t_1', 'en_to_zh', 'Hello', voice: false)},
        {'type': 'turn_update', 'id': 't_2', 'first_text_ms': 90},
      ]);
      expect(t.saved, 2);
      expect(t.items, contains('Without voice: t_1'));
      expect(t.text, [650, 640]);
    });
    test('(c) a v2 restart after a failed row is not one without a drop', () {
      final call = write('failed.jsonl', [
        start('failed'),
        {'type': 'trace', 'event': 'connection', 'at_ms': 40, 'state': 'open'},
        {'type': 'trace', 'event': 'connection', 'at_ms': 60000, 'state': 'failed', 'reason': 'handshake'},
        {'type': 'trace', 'event': 'connection', 'at_ms': 61000, 'state': 'open'},
        end,
      ]);
      expect(readV2(call).events[Fault.restart], 0);
    });
    test('(d) an echo drop made while the voice was sounding hides its place from lost speech', () {
      final call = write('echo.jsonl', [
        start('echo'),
        ...said('s1', 'en', 'Is the room still free?', 16000, 48000),
        {
          'type': 'trace',
          'event': 'ignored',
          'reason': 'echo',
          'heard_text': '房间还空着吗',
          'start_sample': 60000,
          'end_sample': 90000,
          'speech_start_mono_ms': 3700,
          'voice_end_mono_ms': 5000,
        },
        end,
      ]);
      final replays = [
        for (final r in ['a', 'b'])
          write('echo_replay_$r.jsonl', [
            start('echo_replay_$r', recognizer: 'fixture-recognizer-$r'),
            ...said('s1', 'en', 'Is the room still free?', 16000, 48000),
            ...said('s2', 'zh', '房间还空着吗', 60000, 90000),
          ]),
      ];
      expect(readV2(call, inputs: V2Inputs(replays: replays)).events[Fault.lost], 0);
    });
    test('(e) a turn_removed row removes its turn for good', () {
      final t = v1Of([
        v1Start,
        turn('t_1', 'en_to_zh', 'Hello'),
        turn('t_2', 'en_to_zh', 'Hello again'),
        {'type': 'turn_removed', 'id': 't_2'},
        {'type': 'turn_update', 'id': 't_2', 'first_text_ms': 90},
      ]);
      expect(t.saved, 1);
    });
    test('(f) a reply thrown away for a reason other than language or duplicate, with speech heard, is lost', () {
      final t = v1Of([
        v1Start,
        turn('t_1', 'en_to_zh', 'Hello'),
        {
          'type': 'dropped_reply',
          'timestamp': '2026-12-04T10:00:05.000',
          'reason': 'noise',
          'heard_text': 'Can you hear me',
        },
        {'type': 'dropped_reply', 'timestamp': '2026-12-04T10:00:06.000', 'reason': 'noise', 'heard_text': '[cough]'},
      ]);
      expect(t.lost, 1);
      expect(t.items, contains('Lost: reply thrown away (noise) at 10:00:05.000'));
    });
    test('(g) a v1 turn that is a sound tag or outside the pair is not speech', () {
      final t = v1Of([
        v1Start,
        turn('t_1', 'en_to_zh', '[laughter]'),
        turn('t_2', 'zh_to_en', 'สวัสดีครับ'),
        turn('t_3', 'en_to_zh', 'Hello'),
      ]);
      expect((t.events[Fault.notSpeech], t.events[Fault.wrongDirection]), (2, 0));
    });
    test("(h) v1's green marks: the badge its History showed, \"Amount matched (2 recognizers)\"", () {
      // Second round, point 4: `verifiedSecondAsr` of v1's `factVerificationState`, from the journal's fields.
      // Before, t_2 (matching figures, no second check) was expected to be listed.
      const ok = {
        'has_mismatch': false,
        'source_numbers': ['500 CNY'],
        'target_numbers': ['500 CNY'],
      };
      const mismatch = {
        'has_mismatch': true,
        'source_numbers': ['500 CNY'],
        'target_numbers': ['500 CNY'],
        'missing_in_target': ['50 CNY'],
      };
      Map<String, Object?> checked(String id, Map<String, Object?> own, [Map<String, Object?>? second]) => {
        ...turn(id, 'en_to_zh', 'It is 500 yuan'),
        'number_check': own,
        'second_asr_check': ?second,
      };
      final t = v1Of([
        v1Start,
        checked('t_1', ok, ok), // the full rule: listed
        checked('t_2', ok), // matching figures, no second check
        checked('t_3', ok, mismatch), // the second check did not match
        checked('t_4', mismatch, ok), // the turn's own check did not match
        checked('t_5', {
          ...ok,
          'unresolved': ['500 CNY'],
        }, ok), // a figure left open
        {...checked('t_6', ok, ok), 'incomplete': true}, // cut off
        {...checked('t_7', ok, ok), 'overlap_unconfirmed': true}, // overlapped
        {...checked('t_8', ok, ok), 'source_transcription_unclear': true}, // unclear
        {...checked('t_9', ok, ok), 'source_clip_truncated': true}, // truncated
        checked('t_10', {'has_mismatch': false}, {'has_mismatch': false}), // no figures in either
      ]);
      expect(t.greens, [startsWith('t_1 | ')]);
    });
    test('(i) a v2 call that ended without session_end lasts from its first row with a time to its last', () {
      final call = write('crashed.jsonl', [
        start('crashed'),
        ...said('s1', 'en', 'Hello there.', 16000, 48000),
        {'type': 'trace', 'event': 'connection', 'at_ms': 40, 'state': 'open'},
        {'type': 'trace', 'event': 'mic', 'at_ms': 125000, 'state': 'resumed'},
      ]);
      expect(readV2(call).durationMs, 125000);
    });
    test('(j) a failed second hearing is no second hearing: the sentence stays not settled', () {
      final heard = File('${tmp.path}/heard.json')
        ..writeAsStringSync(
          jsonEncode({
            'call': 'v2_cross1.jsonl',
            'recording': 'v2_cross1.wav',
            'recognizer': rehear.liveRecognizer,
            'sentences': [
              {'id': 's2', 'start_sample': 96000, 'end_sample': 128000, 'error': 'the service did not answer'},
            ],
          }),
        );
      final second = readSecondHearings(heard, journal: File('$dir/v2_cross1.jsonl'), recording: 'v2_cross1.wav');
      expect(second, isEmpty);
      final out = lines(
        tool.compare([
          '--v2',
          '$dir/v2_cross1.jsonl',
          '--replay',
          '$dir/v2_cross1_replay_1.jsonl',
          '--rehear',
          heard.path,
        ]),
      );
      expect(out, contains('Not settled, wrong direction (no second hearing given): s2'));
    });
  });

  group('Second round (reviews p4a-fixes-votes, points 1 to 11)', () {
    // A call of [rows] with one replay per list of [heard], each of its own recognizer and naming no source.
    List<String> withReplays(String name, List<Object> rows, List<List<Map<String, Object?>>> heard) => [
      '--v2',
      write('$name.jsonl', [start(name), ...rows, end]).path,
      for (final (i, r) in heard.indexed) ...[
        '--replay',
        write('${name}_replay_$i.jsonl', [start('${name}_replay_$i', recognizer: 'fixture-recognizer-$i'), ...r]).path,
      ],
    ];
    // A hearing file of the call [call], made by [recognizer] (none: the key left out).
    File hearing(String call, String name, List<(String, int, int, String, String)> pins,
        {String? recognizer = rehear.liveRecognizer}) =>
        File('${tmp.path}/$name.json')..writeAsStringSync(
          jsonEncode({
            'call': '$call.jsonl',
            'recording': '$call.wav',
            'recognizer': ?recognizer,
            'sentences': [
              for (final (id, a, b, zh, en) in pins) {'id': id, 'start_sample': a, 'end_sample': b, 'zh': zh, 'en': en},
            ],
          }),
        );

    test('2: figures heard differently read the pins, tell a negated figure apart, and join a split replay', () {
      // (a) Codex: no replay; the call hears "fifteen minutes", both pins hear "fifty minutes".
      final bus = write('bus.jsonl', [
        start('bus'),
        ...said('s1', 'en', 'The bus comes in fifteen minutes.', 16000, 48000),
        end,
      ]);
      const fifty = 'The bus comes in fifty minutes.';
      final pinned = hearing('bus', 'bus_heard', [('s1', 16000, 48000, fifty, fifty)]);
      expect(
        lines(tool.compare(['--v2', bus.path, '--rehear', pinned.path])),
        contains(
          'Also: figures heard differently: s1 '
          '(call 15 min; second hearing, Mandarin pin 50 min; second hearing, English pin 50 min)',
        ),
      );
      // (b) A negated figure and a plain one differ.
      final pay = said('s1', 'en', 'Pay 500 yuan.', 16000, 48000);
      final negated =
          tool.compare(withReplays('pay', said('s1', 'en', 'Do not pay 500 yuan.', 16000, 48000), [pay, pay]));
      expect(
        lines(negated),
        contains(
          'Also: figures heard differently: s1 (call 500 CNY (negated); pay_replay_0 500 CNY; pay_replay_1 500 CNY)',
        ),
      );
      // (c) Codex: a replay that split "15 yuan then 50 yuan" into two rows heard the same figures.
      final split = [
        ...said('r1', 'en', 'It costs 15 yuan then', 16000, 30000),
        ...said('r2', 'en', '50 yuan.', 30000, 48000),
      ];
      final call = said('s1', 'en', 'It costs 15 yuan then 50 yuan.', 16000, 48000);
      final joined = lines(tool.compare(withReplays('price', call, [split, split])));
      expect(joined, isNot(contains(startsWith('Also: figures heard differently'))));
    });

    test('5: two others that differ from the call each in its own way settle nothing; the second hearing does', () {
      // Codex: a saved English sentence; one replay hears Mandarin there, the other hears nothing.
      final call = said('s1', 'en', 'Where is the hotel?', 16000, 48000);
      final heard = [said('s1', 'zh', '酒店在哪里？', 16000, 48000), <Map<String, Object?>>[]];
      final need = '${tmp.path}/need.json';
      var out = lines(tool.compare([...withReplays('two_ways', call, heard), '--rehear-list', need]));
      expect(out, contains('Wrong direction | not available | 1 saved | not available'));
      expect(out, contains('Cards for a sound that was not speech | not available | 1 saved | not available'));
      final asked = (jsonDecode(File(need).readAsStringSync()) as JsonMap)['sentences'] as List<Object?>;
      expect([for (final p in asked) (p as JsonMap)['id']], ['s1']);
      // A second hearing that hears English with both pins: 0 and 0.
      const en = 'Where is the hotel?', zh = '酒店在哪里？';
      final english = hearing('two_ways', 'english', [('s1', 16000, 48000, en, en)]);
      out = lines(tool.compare([...withReplays('two_ways', call, heard), '--rehear', english.path]));
      expect(out, contains('Wrong direction | 0 | 1 saved | 0.0 per 100'));
      expect(out, contains('Cards for a sound that was not speech | 0 | 1 saved | 0.0 per 100'));
      // One that hears Mandarin with both pins: one wrong direction.
      final mandarin = hearing('two_ways', 'mandarin', [('s1', 16000, 48000, zh, zh)]);
      out = lines(tool.compare([...withReplays('two_ways', call, heard), '--rehear', mandarin.path]));
      expect(out, contains('Wrong direction | 1 | 1 saved | 100.0 per 100'));
      expect(out, contains('Cards for a sound that was not speech | 0 | 1 saved | 0.0 per 100'));
    });

    // Item 6 of the P1b-2/3 fix round: a re-heard row is English or Mandarin since the decision on the answer, and
    // the second hearing is compared with the row's own language.
    test('P1b-2/3 fix round, 6: a re-heard sentence is wrong only where the second hearing places it on the other side',
        () {
      List<Object> reheard(String lang, String text) => [
            {'type': 'sentence', 'id': 's1', 'lang': 'zh', 'heard_text': 'สวัสดีครับ', 'off_pair': true,
                'start_sample': 16000, 'end_sample': 48000},
            {'type': 'sentence_update', 'id': 's1', 'heard_text': text, 'lang': lang, 'reheard': true},
            {'type': 'sentence_update', 'id': 's1', 'first_text_ms': 400, 'first_audio_mixer_ms': 1200,
                'state': 'played'},
          ];
      const en = 'Are we meeting at the station?', zh = '我们在车站见面吗？';
      for (final (lang, text, pin, wrong)
          in [('en', en, en, 0), ('en', en, zh, 1), ('zh', zh, zh, 0), ('zh', zh, en, 1)]) {
        final name = 'reheard_${lang}_${pin == en ? 'en' : 'zh'}';
        final call = write('$name.jsonl', [start(name), ...reheard(lang, text), end]);
        final heard = hearing(name, '${name}_heard', [('s1', 16000, 48000, pin, pin)]);
        expect(lines(tool.compare(['--v2', call.path, '--rehear', heard.path])),
            contains('Wrong direction | $wrong | 1 saved | ${wrong * 100}.0 per 100'), reason: '$lang row, $pin heard');
      }
    });

    // Antigravity BROKEN 2 of the diff check of fix round 1: the same rows with two replays that agree with the row,
    // so the cross-check does not decide and the second hearing (`_reheard`) does, in both directions.
    test('P1b-2/3 fix round 2: with replays that agree, the second hearing decides a re-heard row, either way', () {
      const en = 'Are we meeting at the station?', zh = '我们在车站见面吗？';
      for (final (lang, text, pin, wrong)
          in [('en', en, en, 0), ('en', en, zh, 1), ('zh', zh, zh, 0), ('zh', zh, en, 1)]) {
        final name = 'agree_${lang}_${pin == en ? 'en' : 'zh'}';
        final rows = [
          {'type': 'sentence', 'id': 's1', 'lang': 'zh', 'heard_text': 'สวัสดีครับ', 'off_pair': true,
              'start_sample': 16000, 'end_sample': 48000},
          {'type': 'sentence_update', 'id': 's1', 'heard_text': text, 'lang': lang, 'reheard': true},
          {'type': 'sentence_update', 'id': 's1', 'first_text_ms': 400, 'first_audio_mixer_ms': 1200,
              'state': 'played'},
        ];
        final agree = said('r1', lang, text, 16000, 48000);
        final heard = hearing(name, '${name}_heard', [('s1', 16000, 48000, pin, pin)]);
        expect(lines(tool.compare([...withReplays(name, rows, [agree, agree]), '--rehear', heard.path])),
            contains('Wrong direction | $wrong | 1 saved | ${wrong * 100}.0 per 100'), reason: '$lang row, $pin heard');
      }
    });

    // Codex BROKEN 4 of the diff check of fix round 1: a sentence outside the pair re-heard in English (or Mandarin)
    // after a later sentence was placed ends `off_pair` on its first hearing; the re-hearing's answer and language
    // are in `reheard_text` and `reheard_lang`. It is speech in that language: not "not speech", heard with the
    // English pin as other re-heard sentences (listed for `tool/rehear.dart`), and wrong where the pins say the other.
    test('P1b-2/3 fix round 2: a row whose re-hearing was kept apart is speech in its language, and is heard again',
        () {
      const en = 'Send it today.', zh = '今天发货。';
      for (final (lang, text) in [('en', en), ('zh', zh)]) {
        final name = 'kept_$lang';
        final rows = [
          {'type': 'sentence', 'id': 's1', 'lang': 'zh', 'heard_text': 'สวัสดีครับ', 'off_pair': true,
              'start_sample': 16000, 'end_sample': 48000},
          {'type': 'sentence_update', 'id': 's1', 'reheard_text': text, 'reheard_lang': lang},
          {'type': 'sentence_update', 'id': 's1', 'state': 'not_translated', 'reason': 'off_pair'},
        ];
        final agree = said('r1', lang, text, 16000, 48000);
        final need = '${tmp.path}/${name}_need.json';
        var out = lines(tool.compare([...withReplays(name, rows, [agree, agree]), '--rehear-list', need]));
        expect(out, contains('Cards for a sound that was not speech | 0 | 1 saved | 0.0 per 100'), reason: lang);
        expect(out, contains('Wrong direction | not available | 1 saved | not available'), reason: lang);
        final asked = (jsonDecode(File(need).readAsStringSync()) as JsonMap)['sentences'] as List<Object?>;
        expect([for (final p in asked) (p as JsonMap)['id']], ['s1'], reason: lang);
        for (final (pin, wrong) in [(text, 0), (lang == 'en' ? zh : en, 1)]) {
          final heard = hearing(name, '${name}_${wrong}_heard', [('s1', 16000, 48000, pin, pin)]);
          out = lines(tool.compare([...withReplays(name, rows, [agree, agree]), '--rehear', heard.path]));
          expect(out, contains('Wrong direction | $wrong | 1 saved | ${wrong * 100}.0 per 100'), reason: '$lang, $pin');
          expect(out, contains('Cards for a sound that was not speech | 0 | 1 saved | 0.0 per 100'));
        }
      }
    });

    test('6: lost places are kept per side and belong only to a saved utterance of their own side', () {
      // Codex, item 2: no row at English 0-16,000, Mandarin 8,000-20,000, English 22,000-36,000; both replays hear
      // all three. By hand: the two English places are one lost utterance (pause 6,000 < 8,800 samples), the
      // Mandarin place is another: 2 lost. The saved English sentence at 200,000 is 1 saved: 2 of 1 + 2 = 3.
      final far = said('s1', 'en', 'See you tomorrow.', 200000, 232000);
      final heard = [
        ...said('r1', 'en', 'Good evening, sir.', 0, 16000),
        ...said('r2', 'zh', '晚上好，先生。', 8000, 20000),
        ...said('r3', 'en', 'A table for two, please.', 22000, 36000),
        ...far,
      ];
      expect(
        lines(tool.compare(withReplays('two_sides', far, [heard, heard]))),
        contains('Lost speech | 2 | 1 saved + 2 lost = 3 | 66.7 per 100'),
      );
      // Codex, BROKEN 1: saved English 0-16,000 and 24,000-40,000 (one utterance: pause 8,000) and Mandarin
      // 17,000-19,800; both replays also hear Mandarin 20,400-23,300 and English 42,000-52,000. By hand: the
      // Mandarin place lies 600 samples after the Mandarin utterance (inside it), the English place 2,000 after the
      // English one (inside it): 2 faulty utterances of 2 saved, none lost whole: 2 of 2 + 0.
      final s1 = said('s1', 'en', 'I would like the fish.', 0, 16000);
      final s3 = said('s3', 'en', 'And a glass of water.', 24000, 40000);
      final saved = [...s1, ...said('s2', 'zh', '好的。', 17000, 19800), ...s3];
      final more = [
        ...saved,
        ...said('r4', 'zh', '还要别的吗？', 20400, 23300),
        ...said('r5', 'en', 'No, that is all.', 42000, 52000),
      ];
      var out = lines(tool.compare(withReplays('each_side', saved, [more, more])));
      expect(out, contains('Lost speech | 2 | 2 saved + 0 lost = 2 | 100.0 per 100'));
      expect(out, contains('Lost: samples 20400 to 23300, inside the utterance of s2'));
      expect(out, contains('Lost: samples 42000 to 52000, inside the utterance of s1'));
      // A Mandarin place inside the English utterance's span, with no Mandarin utterance near it: a whole lost
      // utterance of its side. By hand: 1 saved (s1 and s3 joined), 1 lost: 1 of 1 + 1 = 2.
      final english = [...s1, ...s3];
      final mandarin = [...english, ...said('r6', 'zh', '请问几位？', 18000, 22000)];
      out = lines(tool.compare(withReplays('other_side', english, [mandarin, mandarin])));
      expect(out, contains('Lost speech | 1 | 1 saved + 1 lost = 2 | 50.0 per 100'));
      expect(out, contains('Lost: samples 18000 to 22000, a whole utterance'));
    });

    test('7: the script matcher counts repeated words, and takes from the next row only when it must', () {
      Row row(String text, int at) => {'heard_text': text, 'start_sample': at};
      expect(scriptWithoutRow(['Please go now', 'Now'], [row('Please go', 0), row('Now', 100)]), isEmpty);
      expect(scriptWithoutRow(['Go go go', 'Go go go'], [row('Go go go', 0)]), [(2, 'Go go go')]);
      // The first round's cases: two scripted "Yes" and one saved lose one; a line split over two rows is held.
      expect(scriptWithoutRow(['Yes.', 'Yes.'], [row('Yes.', 0)]), [(2, 'Yes.')]);
      final split = [row('Is the room', 0), row('still free this week?', 100)];
      expect(scriptWithoutRow(['Is the room still free this week?'], split), isEmpty);
    });

    test('8: a replay of another recording is refused; a hearing list that names no call is refused', () async {
      final call = said('s1', 'en', 'Where is the hotel?', 16000, 48000);
      final args = withReplays('source', call, [call, call]);
      expect(() => tool.compare(args), returnsNormally, reason: 'replays that name no source are taken as they are');
      final other = write('source_other.jsonl', [
        {...start('source_other', recognizer: 'fixture-recognizer-9'), 'replay_of': 'another_call.wav'},
        ...call,
      ]);
      expect(
        () => tool.compare([...args.take(4), '--replay', other.path]),
        throwsA(
          isFormatException.having(
            (e) => e.message,
            'message',
            allOf(contains('another_call.wav'), contains('source.wav')),
          ),
        ),
      );
      final named = write('source_named.jsonl', [
        {...start('source_named', recognizer: 'fixture-recognizer-9'), 'replay_of': 'source.wav'},
        ...call,
      ]);
      expect(() => tool.compare([...args.take(4), '--replay', named.path]), returnsNormally);
      // (b) rehear.dart: a list without `call` would have written `call: null`.
      final wav = File('${tmp.path}/source.wav')..writeAsBytesSync(wavBytes(Uint8List(64000), 16000));
      final list = File('${tmp.path}/list.json')
        ..writeAsStringSync(
          jsonEncode({
            'sentences': [
              {'id': 's1', 'start_sample': 16000, 'end_sample': 48000},
            ],
          }),
        );
      final out = '${tmp.path}/heard_out.json';
      final o = rehear.parseArgs(['--wav', wav.path, '--list', list.path, '--out', out]);
      await expectLater(rehear.run(o, recognizer: EchoRehearer('')), throwsFormatException);
      expect(File(out).existsSync(), isFalse);
    });

    test('9: a hearing file of the stand-in, or of no named recognizer, is no evidence', () {
      final call = write('stand_in.jsonl', [start('stand_in'), ...said('s1', 'en', 'Hello there.', 16000, 48000), end]);
      for (final rec in ['fake', null]) {
        final file = hearing('stand_in', 'by_${rec ?? 'none'}', [('s1', 16000, 48000, '', '')], recognizer: rec);
        expect(
          () => tool.compare(['--v2', call.path, '--rehear', file.path]),
          throwsA(isFormatException.having((e) => e.message, 'message', contains('the stand-in hears nothing'))),
          reason: '$rec',
        );
      }
      final real = hearing('stand_in', 'real', [('s1', 16000, 48000, 'Hello there.', 'Hello there.')]);
      expect(
        lines(tool.compare(['--v2', call.path, '--rehear', real.path])),
        contains('Wrong direction | 0 | 1 saved | 0.0 per 100'),
      );
    });

    test("11: the first app's rows pair one to one into moments, whatever rows of their own kind lie between", () {
      Map<String, Object?> row(String dir, String time) => {'direction': dir, 'timestamp': '2026-12-04T10:00:$time'};
      String at(Map<String, Object?> r) => '${r['direction']} ${'${r['timestamp']}'.split(':').last}';
      // Codex: EN, EN, ZH, ZH at 0, 200, 250 and 400 ms are two moments.
      final m = moments([row('en', '00.000'), row('en', '00.200'), row('zh', '00.250'), row('zh', '00.400')]);
      expect([for (final x in m) x.map(at).toList()], [
        ['en 00.000', 'zh 00.250'],
        ['en 00.200', 'zh 00.400'],
      ]);
      // Three rows of one kind from three times stay three moments; two of two kinds in one second are one.
      expect(moments([row('en', '00.000'), row('en', '01.500'), row('en', '03.000')]).length, 3);
      expect(moments([row('en', '20.000'), row('zh', '20.015')]).length, 1);
    });
  });

  group("Six tests added after the coordinator's plants", () {
    test('a merged lost place takes the longer end of the two it joins', () {
      // Both replays hear one English stretch the call has no row for, with different ends; no echo drop there.
      final far = said('s1', 'en', 'See you tomorrow.', 200000, 232000);
      final call = write('merged.jsonl', [start('merged'), ...far, end]);
      final a = write('merged_replay_a.jsonl', [
        start('merged_replay_a', recognizer: 'fixture-recognizer-a'),
        ...said('r1', 'en', 'Good evening, sir.', 100000, 120000),
        ...far,
      ]);
      final b = write('merged_replay_b.jsonl', [
        start('merged_replay_b', recognizer: 'fixture-recognizer-b'),
        ...said('r1', 'en', 'Good evening, sir, and welcome.', 110000, 140000),
        ...far,
      ]);
      final places = lostPlaces(CallRecord.read(call), [CallRecord.read(a), CallRecord.read(b)]);
      expect([for (final p in places) (p.start, p.end, p.lang)], [(100000, 140000, 'en')]);
      final out = lines(tool.compare(['--v2', call.path, '--replay', a.path, '--replay', b.path]));
      expect(out, contains('Lost: samples 100000 to 140000, a whole utterance'));
      expect(out, contains('Lost speech | 1 | 1 saved + 1 lost = 2 | 50.0 per 100'));
    });

    test('the script: exactly half of a line in one row holds it, and then nothing is taken from the next row', () {
      Row row(String text, int at) => {'heard_text': text, 'start_sample': at};
      // Two of four words, no next row: held. One of four: lost.
      expect(scriptWithoutRow(['Where is the bank?'], [row('Where is', 0)]), isEmpty);
      expect(scriptWithoutRow(['Where is the bank?'], [row('Where are you', 0)]), [(1, 'Where is the bank?')]);
      // The row alone holds exactly half of the first line, so its match takes nothing from the next row, and the
      // next row still holds the second line. (With no next row, or one holding none of the line's words, the
      // two-row branch holds the line as well, so only the words left in the next row show which branch matched.)
      expect(scriptWithoutRow(['Where is the bank?', 'The bank.'], [row('Where is', 0), row('The bank', 100)]),
          isEmpty);
    });

    test('a call that names no recording takes no replay that names a source', () {
      final call = write('unnamed.jsonl', [
        {...start('unnamed')}..remove('recording'),
        ...said('s1', 'en', 'Where is the hotel?', 16000, 48000),
        end,
      ]);
      final replay = write('unnamed_replay.jsonl', [
        {...start('unnamed_replay', recognizer: 'fixture-recognizer-1'), 'replay_of': 'unnamed.wav'},
        ...said('s1', 'en', 'Where is the hotel?', 16000, 48000),
      ]);
      expect(
        () => tool.compare(['--v2', call.path, '--replay', replay.path]),
        throwsA(
          isFormatException.having(
            (e) => e.message,
            'message',
            allOf(contains('unnamed.wav'), contains('(the call names none)')),
          ),
        ),
      );
    });

    test('a pin that heard nothing is no hearing of figures', () {
      final call = write('pins.jsonl', [start('pins'), ...said('s1', 'en', 'It costs 500 yuan.', 16000, 48000), end]);
      File pinned(String name, String en) => File('${tmp.path}/$name.json')
        ..writeAsStringSync(
          jsonEncode({
            'call': 'pins.jsonl',
            'recording': 'pins.wav',
            'recognizer': rehear.liveRecognizer,
            'sentences': [
              {'id': 's1', 'start_sample': 16000, 'end_sample': 48000, 'zh': '', 'en': en},
            ],
          }),
        );
      // The Mandarin pin heard nothing, the English pin the call's figure: no line.
      var out = lines(tool.compare(['--v2', call.path, '--rehear', pinned('same', 'It costs 500 yuan.').path]));
      expect(out, isNot(contains(startsWith('Also: figures heard differently'))));
      // The English pin is still read: another figure there is listed, the empty Mandarin pin is not.
      out = lines(tool.compare(['--v2', call.path, '--rehear', pinned('other', 'It costs 50 yuan.').path]));
      expect(out, contains('Also: figures heard differently: s1 (call 500 CNY; second hearing, English pin 50 CNY)'));
    });

    test("the first app's green: figures found only by the turn's own check", () {
      final t = v1Of([
        v1Start,
        {
          ...turn('t_1', 'en_to_zh', 'It is 500 yuan'),
          'number_check': {
            'has_mismatch': false,
            'source_numbers': ['500 CNY'],
            'target_numbers': ['500 CNY'],
          },
          'second_asr_check': {'has_mismatch': false, 'source_numbers': [], 'target_numbers': []},
        },
      ]);
      expect(t.greens, [startsWith('t_1 | ')]);
    });

    test('no restart note when only one direction saved turns', () {
      // zh_to_en reopens alone after its first open, but every saved turn is en_to_zh: no duplicate across two
      // clocks can exist, so no note.
      final t = v1Of([
        v1Start,
        open('en_to_zh', '00.000'),
        open('zh_to_en', '00.010'),
        turn('t_1', 'en_to_zh', 'Where is the station', time: '09.900', at: 9000),
        open('zh_to_en', '10.000', 'restart: connection closed (1002)'),
        turn('t_2', 'en_to_zh', 'And the bus stop', time: '12.100', at: 12000),
      ]);
      expect(t.notes, isEmpty);
    });
  });

  group('The pass on medium findings (reviews p4a-fixes-2-votes, points 1 to 9)', () {
    // A call of [rows] with one replay per list of [heard], each of its own recognizer and naming no source.
    List<String> withReplays(String name, List<Object> rows, List<List<Map<String, Object?>>> heard) => [
      '--v2',
      write('$name.jsonl', [start(name), ...rows, end]).path,
      for (final (i, r) in heard.indexed) ...[
        '--replay',
        write('${name}_replay_$i.jsonl', [start('${name}_replay_$i', recognizer: 'fixture-recognizer-$i'), ...r]).path,
      ],
    ];
    // A late echo drop: it began after the voice had ended.
    Map<String, Object?> lateDrop(String text, int a, int b) => {
      'type': 'trace',
      'event': 'ignored',
      'reason': 'echo',
      'heard_text': text,
      'start_sample': a,
      'end_sample': b,
      'speech_start_mono_ms': 8700,
      'voice_end_mono_ms': 8500,
    };
    final far = said('s1', 'en', 'See you tomorrow.', 200000, 232000);

    // Point 1 was taken back (reviews p4a-medium-votes): lost places are counted per side again, joined under 0.55 s.
    // The cases are the reviewers' against the cluster rule, each through the whole comparison.
    test('1 taken back, A1: a replay boundary 125 ms after the saved one leaves one lost utterance', () {
      // The call saved Mandarin 10,000-25,000; both replays end it at 27,000 and hear English 26,000-40,000. By
      // hand: the Mandarin rows touch the saved sentence and are no place; the English place is outside every saved
      // utterance (none is English): 1 lost, 1 event; 1 saved + 1 lost = 2.
      final call = said('s1', 'zh', '我们明天见。', 10000, 25000);
      final heard = [
        ...said('r1', 'zh', '我们明天见。', 10000, 27000),
        ...said('r2', 'en', 'Good evening, sir.', 26000, 40000),
      ];
      expect(
        lines(tool.compare(withReplays('late_end', call, [heard, heard]))),
        contains('Lost speech | 1 | 1 saved + 1 lost = 2 | 50.0 per 100'),
      );
    });

    test('1 taken back, A2 and X1: English, Mandarin and English again 0.625 s later are three lost utterances', () {
      // Nothing saved there. By hand: the English places are 10,000 samples apart (8,800 joins): 2 English and 1
      // Mandarin, 3 lost, 3 events; 1 saved + 3 lost = 4.
      final heard = [
        ...said('r1', 'en', 'Good evening, sir.', 0, 16000),
        ...said('r2', 'zh', '晚上好，先生。', 12000, 30000),
        ...said('r3', 'en', 'A table for two.', 26000, 42000),
        ...far,
      ];
      expect(
        lines(tool.compare(withReplays('three_lost', far, [heard, heard]))),
        contains('Lost speech | 3 | 1 saved + 3 lost = 4 | 75.0 per 100'),
      );
    });

    test('1 taken back, A1b: a Mandarin place inside a saved utterance and an English one outside are two events', () {
      // The call saved Mandarin 0-10,000; both replays also hear Mandarin 12,000-28,000 (2,000 after it: inside its
      // utterance) and English 20,000-36,000 (no English utterance: a whole one). 1 lost, 2 events; 1 + 1 = 2.
      final call = said('s1', 'zh', '我们走吧。', 0, 10000);
      final heard = [
        ...said('r1', 'zh', '我们走吧。', 0, 10000),
        ...said('r2', 'zh', '晚上好，先生。', 12000, 28000),
        ...said('r3', 'en', 'Good evening, sir.', 20000, 36000),
      ];
      final out = lines(tool.compare(withReplays('inside_outside', call, [heard, heard])));
      expect(out, contains('Lost speech | 2 | 1 saved + 1 lost = 2 | 100.0 per 100'));
      expect(out, contains('Lost: samples 12000 to 28000, inside the utterance of s1'));
      expect(out, contains('Lost: samples 20000 to 36000, a whole utterance'));
    });

    test('1 taken back, X broken 1: the order of the replays does not change the count', () {
      // Replay "en" hears English 16,000-32,000, replay "zh" Mandarin there; both hear English 36,000-48,000. By
      // hand, per side: English 16,000-32,000 is 1, Mandarin 16,000-32,000 is 1, English 36,000-48,000 lies 4,000
      // after the last English place (under 8,800): joined. 2 lost in either order. (That one stretch heard in two
      // languages counts on both sides is the written-down fault; what this test holds is the order.)
      final en = [
        ...said('r1', 'en', 'Good evening, sir.', 16000, 32000),
        ...said('r2', 'en', 'A table for two.', 36000, 48000),
        ...far,
      ];
      final zh = [
        ...said('r1', 'zh', '晚上好，先生。', 16000, 32000),
        ...said('r2', 'en', 'A table for two.', 36000, 48000),
        ...far,
      ];
      String lostLine(List<List<Map<String, Object?>>> order) =>
          lines(tool.compare(withReplays('order', far, order))).firstWhere((l) => l.startsWith('Lost speech |'));
      expect(lostLine([en, zh]), 'Lost speech | 2 | 1 saved + 2 lost = 3 | 66.7 per 100');
      expect(lostLine([zh, en]), 'Lost speech | 2 | 1 saved + 2 lost = 3 | 66.7 per 100');
    });

    test('3: two late echo drops that start on one sample are named by start and end', () {
      final call = [
        ...said('s1', 'en', 'Is the room still free?', 16000, 48000),
        ...said('s2', 'zh', '还有一间房。', 96000, 128000),
        lateDrop('好的', 130000, 136000),
        lateDrop('好的我们走吧', 130000, 144000),
      ];
      final heard = call.take(4).toList();
      List<String> args(List<String> more) => [...withReplays('same_start', call, [heard, heard]), ...more];
      // Codex: a plain 130000 named both drops, the one checked and the one not.
      expect(
        () => tool.compare(args(['--echo-own', '130000'])),
        throwsA(isFormatException.having((e) => e.message, 'message', contains('130000:END'))),
      );
      // One named by start and end leaves the other unchecked.
      final one = lines(tool.compare(args(['--echo-own', '130000:136000'])));
      expect(one, contains(startsWith('Lost speech | not available')));
      // By hand: the longer drop, a person, is Mandarin 2,000 samples after s2 (inside its utterance): 1 faulty
      // utterance of 2 saved, none lost whole.
      final out = lines(tool.compare(args(['--echo-own', '130000:136000', '--echo-person', '130000:144000'])));
      expect(out, contains('Lost speech | 1 | 2 saved + 0 lost = 2 | 50.0 per 100'));
      expect(out, contains('Lost: samples 130000 to 144000, inside the utterance of s2'));
      // A start and end that name no drop, or a malformed value, are errors.
      expect(() => tool.compare(args(['--echo-own', '130000:140000'])), throwsFormatException);
      expect(() => tool.compare(args(['--echo-own', '130000:x'])), throwsFormatException);
    });

    test('4: a pin that returns a sound tag is no hearing of figures', () {
      // Codex: the call and the English pin hear 500 yuan, the Mandarin pin returns "[cough]".
      final call = write('cough.jsonl', [start('cough'), ...said('s1', 'en', 'It costs 500 yuan.', 16000, 48000), end]);
      final heard = File('${tmp.path}/cough.json')
        ..writeAsStringSync(
          jsonEncode({
            'call': 'cough.jsonl',
            'recording': 'cough.wav',
            'recognizer': rehear.liveRecognizer,
            'sentences': [
              {'id': 's1', 'start_sample': 16000, 'end_sample': 48000, 'zh': '[cough]', 'en': 'It costs 500 yuan.'},
            ],
          }),
        );
      final out = lines(tool.compare(['--v2', call.path, '--rehear', heard.path]));
      expect(out, isNot(contains(startsWith('Also: figures heard differently'))));
    });

    test("5: a person's echo drop whose text names no language belongs to the utterance whose span holds it", () {
      // Codex: two Mandarin sentences joined into one utterance (pause 6,000), the drop "500" between them, and one
      // earlier English utterance. By hand: the drop has no side; the Mandarin utterance's span (96,000 to 128,000)
      // holds it: 1 faulty utterance of 2 saved, none lost whole: 1 of 2 + 0 (it was 1 lost of 3).
      final saved = [
        ...said('s1', 'en', 'Is the room still free?', 16000, 48000),
        ...said('s2', 'zh', '还有一间房。', 96000, 112000),
        ...said('s3', 'zh', '在三楼。', 118000, 128000),
      ];
      final args = withReplays('digits', [...saved, lateDrop('500', 113000, 116000)], [saved, saved]);
      final out = lines(tool.compare([...args, '--echo-person', '113000']));
      expect(out, contains('Lost speech | 1 | 2 saved + 0 lost = 2 | 50.0 per 100'));
      expect(out, contains('Lost: samples 113000 to 116000, inside the utterance of s2'));
    });

    test('6: two places of one replay that start on one sample in two languages get two ids and two hearings', () {
      // Codex: one replay hears English 16,000-24,000 and Mandarin 16,000-40,000 where the call has no row.
      final heard = [
        ...said('r1', 'en', 'Good evening.', 16000, 24000),
        ...said('r2', 'zh', '晚上好，先生，欢迎光临。', 16000, 40000),
        ...far,
      ];
      final need = '${tmp.path}/gaps.json';
      tool.compare([...withReplays('ids', far, [heard]), '--rehear-list', need]);
      final asked = (jsonDecode(File(need).readAsStringSync()) as JsonMap)['sentences'] as List<Object?>;
      expect([for (final p in asked) (p as JsonMap)['id']], unorderedEquals(['gap_16000_en', 'gap_16000_zh']));
      // The English place's pins hear nothing, the Mandarin place's hear Mandarin: only the Mandarin place is lost.
      final pins = File('${tmp.path}/ids_heard.json')
        ..writeAsStringSync(
          jsonEncode({
            'call': 'ids.jsonl',
            'recording': 'ids.wav',
            'recognizer': rehear.liveRecognizer,
            'sentences': [
              {'id': 'gap_16000_en', 'start_sample': 16000, 'end_sample': 24000, 'zh': '', 'en': ''},
              {'id': 'gap_16000_zh', 'start_sample': 16000, 'end_sample': 40000, 'zh': '晚上好。', 'en': '晚上好。'},
            ],
          }),
        );
      final out = lines(tool.compare([...withReplays('ids', far, [heard]), '--rehear', pins.path]));
      expect(out, contains('Lost: samples 16000 to 40000, a whole utterance'));
      expect(out, isNot(contains('Lost: samples 16000 to 24000, a whole utterance')));
      expect(out, contains('Lost speech | 1 | 1 saved + 1 lost = 2 | 50.0 per 100'));
    });

    test('7: a replay row that only touches a sentence is not its hearing of that sentence', () {
      // Codex: 15 yuan and 50 yuan in consecutive sentences; the replays put the boundary 160 samples earlier.
      final call = [
        ...said('s1', 'en', 'It costs 15 yuan.', 16000, 32000),
        ...said('s2', 'en', 'And 50 yuan more.', 32000, 48000),
      ];
      final early = [
        ...said('r1', 'en', 'It costs 15 yuan.', 16000, 31840),
        ...said('r2', 'en', 'And 50 yuan more.', 31840, 48000),
      ];
      final out = lines(tool.compare(withReplays('boundary', call, [early, early])));
      expect(out, isNot(contains(startsWith('Also: figures heard differently'))));
    });

    test('8: a replay of the reading the call itself replays is taken', () {
      // Codex: a new build and another recognizer both replay the scripted reading.wav.
      final rows = said('s1', 'en', 'Where is the hotel?', 16000, 48000);
      final call = write('new_build.jsonl', [
        {...start('new_build'), 'mode': 'replay', 'replay_of': 'reading.wav'},
        ...rows,
        end,
      ]);
      File replayOf(String name, String source) => write('$name.jsonl', [
        {...start(name, recognizer: 'fixture-recognizer-$name'), 'replay_of': source},
        ...rows,
      ]);
      expect(() => tool.compare(['--v2', call.path, '--replay', replayOf('alt', 'reading.wav').path]), returnsNormally);
      expect(
        () => tool.compare(['--v2', call.path, '--replay', replayOf('other', 'other.wav').path]),
        throwsA(isFormatException.having((e) => e.message, 'message', contains('other.wav'))),
      );
    });

    test('9: two first opens a second or more apart give one note; less than a second apart, none', () {
      List<Map<String, Object?>> rows(String second) => [
        v1Start,
        open('en_to_zh', '00.000'),
        open('zh_to_en', second),
        turn('t_1', 'en_to_zh', 'Where is the station', time: '10.500', at: 10000),
        turn('t_2', 'zh_to_en', '火车站在哪里', time: '12.600', at: 12000),
      ];
      final apart = v1Of(rows('01.000')).notes;
      expect(apart, [startsWith('Duplicates across the two connections cannot be seen on this call: ')]);
      expect(apart.single, isNot(contains('restart')));
      expect(v1Of(rows('00.900')).notes, isEmpty);
    });
  });
}
