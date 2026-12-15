// P4a: tool/compare.dart against the tables written by hand before the tool existed
// (test/fixtures/compare/expected/, commit e420c4a), and its rules one by one.
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/demo/demo.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/store/journal.dart';

import '../tool/compare.dart' as tool;
import '../tool/compare_hearings.dart';
import '../tool/compare_stats.dart';
import '../tool/compare_table.dart';
import '../tool/compare_v1.dart';
import '../tool/compare_v2.dart';
import '../tool/replay.dart' as replay_tool;
import '../tool/replay_engine.dart';
import 'fakes/fake_clock.dart';

const String dir = 'test/fixtures/compare';

/// The command line for one fixture call: a v1 journal, or a v2 journal with its replays (`<name>_replay_*`), its
/// second hearings (`<name>_rehear.json`) and its script (`<name>.txt`), found by their names.
List<String> argsFor(String name) {
  if (name.startsWith('v1_')) return ['--v1', '$dir/$name.jsonl'];
  final replays = [
    for (final f in Directory(dir).listSync().whereType<File>())
      if (f.uri.pathSegments.last.startsWith('${name}_replay_')) f.path.replaceAll(r'\', '/'),
  ]..sort();
  return [
    '--v2', '$dir/$name.jsonl',
    for (final r in replays) ...['--replay', r],
    if (File('$dir/${name}_rehear.json').existsSync()) ...['--rehear', '$dir/${name}_rehear.json'],
    if (File('$dir/$name.txt').existsSync()) ...['--script', '$dir/$name.txt'],
  ];
}

/// The replays of a fixture call, as files.
List<File> replaysOf(String name) {
  final args = argsFor(name);
  return [for (var i = 0; i < args.length; i++) if (args[i] == '--replay') File(args[i + 1])];
}

/// The block of [output] that starts with [header], up to the next header.
List<String> block(String output, String header) {
  final lines = output.split('\n').map((l) => l.trimRight()).toList();
  final at = lines.indexOf(header);
  expect(at, isNot(-1), reason: 'no block "$header" in:\n$output');
  final rest = lines.skip(at + 1).toList();
  final end = rest.indexWhere((l) => l.startsWith('== '));
  return [header, ...end < 0 ? rest : rest.take(end)];
}

/// The lines of a table written by hand, without the line ends a checkout may add.
List<String> expected(String name) =>
    File('$dir/expected/$name.txt').readAsLinesSync().map((l) => l.trimRight()).where((l) => l.isNotEmpty).toList();

void expectTable(String output, String name) {
  final want = expected(name);
  final got = block(output, want.first);
  for (final line in want.skip(1)) {
    expect(got, contains(line), reason: 'table $name:\n${got.join('\n')}');
  }
}

void main() {
  group('The tables written by hand before the tool', () {
    for (final name in ['v1_call_a', 'v1_call_b']) {
      test('v1: $name, the build-37 call of that shape', () => expectTable(tool.compare(argsFor(name)), name));
    }
    test('v1: the two calls taken together', () {
      expectTable(tool.compare([...argsFor('v1_call_a'), ...argsFor('v1_call_b')]), 'v1_app');
    });
    for (final name in [
      'v2_duplicate', 'v2_lost', 'v2_wrong_direction', 'v2_not_speech', 'v2_restart', 'v2_no_voice', //
      'v2_green_swap', 'v2_script', 'v2_worked_case', 'v2_speed', 'v2_no_recording', 'v2_join', 'v2_cross3',
      'v2_cross1',
    ]) {
      test('v2: $name', () => expectTable(tool.compare(argsFor(name)), name));
    }
    test('the chance test between the two v1 calls and the worked case', () {
      final out = tool.compare([...argsFor('v1_call_a'), ...argsFor('v1_call_b'), ...argsFor('v2_worked_case')]);
      for (final line in expected('chance_test')) {
        expect(out.split('\n').map((l) => l.trimRight()), contains(line));
      }
    });
  });

  test('v1, the gate: the 4 Dec call and the other build-37 call give what README row P4a says', () {
    final a = readV1(File('$dir/v1_call_a.jsonl')), b = readV1(File('$dir/v1_call_b.jsonl'));
    expect((a.saved, a.events[Fault.duplicate], a.events[Fault.lost], a.events[Fault.restart]), (8, 1, 0, 2));
    expect(a.also, containsAll(['Also: replies thrown away 6 (language 5, empty 1)',
        'Also: no-reply rows 34, with speech detected 0', 'Also: restart rows 4 (restart: no reaction to speech)',
        'Also: planned refreshes 2 rows']));
    expect(b.saved, 5);
    expect(b.also, contains('Also: no-reply rows 4, with speech detected 3'));
    expect(b.also, contains(startsWith('Also: connection closes 5 (')));
  });

  test('a v2 journal with a fault never prints 0 for it', () {
    final faults = {
      'v2_duplicate': Fault.duplicate, 'v2_lost': Fault.lost, 'v2_wrong_direction': Fault.wrongDirection,
      'v2_not_speech': Fault.notSpeech, 'v2_restart': Fault.restart, 'v2_no_voice': Fault.noVoice,
    };
    for (final MapEntry(key: name, value: fault) in faults.entries) {
      final t = readV2(File('$dir/$name.jsonl'), inputs: V2Inputs(replays: replaysOf(name)));
      expect(t.events[fault], greaterThan(0), reason: name);
    }
    // The tool cannot see a swap: the swapped sentence is in the list of green sentences.
    final green = readV2(File('$dir/v2_green_swap.jsonl'));
    expect(green.greens, contains(startsWith('s1 | Two rooms')));
  });

  test('without a recording the counts that need one are "not available", never 0', () {
    final t = readV2(File('$dir/v2_no_recording.jsonl'));
    for (final f in [Fault.lost, Fault.wrongDirection, Fault.notSpeech]) {
      expect(t.events[f], isNull);
      final outOf = f == Fault.lost ? 'not available' : '3 saved';
      expect(t.countLine(f), '${f.title} | not available | $outOf | not available');
    }
    expect(t.lost, isNull);
    final zero = RegExp(r'^(Lost speech|Wrong direction|Cards for a sound[^|]*) \| 0 ', multiLine: true);
    expect(t.render(), isNot(contains(zero)));
  });

  test('the 0.55 s join: a pause of 549.9 ms joins one side, 550 ms does not, and the other side never', () {
    Row s(String id, String lang, int a, int b) => {'id': id, 'lang': lang, 'start_sample': a, 'end_sample': b};
    final u = utterancesOf([
      s('a', 'en', 0, 16000), s('b', 'en', 16000 + 8799, 40000), // 8799 samples: 549.9 ms
      s('c', 'en', 40000 + 8800, 60000), // 550 ms: a new utterance
      s('d', 'zh', 60000, 70000), // the other side, no pause
    ]);
    expect([for (final x in u) x.sentences.map((s) => s['id']).join()], ['ab', 'c', 'd']);
    // Two faulty sentences in one utterance count once (v2_join: s1 and s2 without voice).
    final t = readV2(File('$dir/v2_join.jsonl'));
    expect((t.saved, t.events[Fault.noVoice]), (3, 1));
  });

  group("The replay cross-check (section 7's first paragraph)", () {
    const zh = (speech: true, lang: Lang.zh), en = (speech: true, lang: Lang.en);
    bool notEn(Claim c) => c.speech && c.lang != Lang.en; // a sentence the call heard as English
    SecondHearing heard(String zhPin, String enPin) => SecondHearing('s', 0, 1, zhPin, enPin);

    test('a hearing is wrong where at least two others agree against it', () {
      expect(crossCheck([zh, zh, en], notEn, null), Outcome.wrong);
      expect(crossCheck([zh, en, en], notEn, null), Outcome.agrees);
      expect(crossCheck([zh, heardNothing, heardNothing], (c) => !c.speech, null), Outcome.wrong);
    });
    test('with fewer than two others, the second hearing settles a disagreement', () {
      expect(crossCheck([en], notEn, null), Outcome.agrees, reason: 'no disagreement, nothing to settle');
      expect(crossCheck([zh], notEn, null), Outcome.unheard);
      expect(crossCheck([zh], notEn, heard('我们走吧', '我们走吧')), Outcome.wrong, reason: 'it sides with the other');
      expect(crossCheck([zh], notEn, heard('Let us go', 'Let us go')), Outcome.agrees);
      expect(crossCheck([], notEn, heard('我们走吧', '我们走吧')), Outcome.wrong, reason: 'with none, it is the reference');
    });
    test('two pinned hearings that disagree leave the sentence unsettled', () {
      expect(heard('哪里可以停车', 'Where can I park').claim, isNull);
      expect(heard('', 'Where can I park').claim, isNull);
      expect(crossCheck([zh], notEn, heard('哪里可以停车', 'Where can I park')), Outcome.split);
      expect(heard('', '').claim, heardNothing);
    });
  });

  group('The chance test', () {
    test("one-sided Fisher on Fisher's own tea table (3 of 4 against 1 of 4: 17/70, Fisher 1935)", () {
      expect(fisherWorse(v2Faulty: 3, v2Total: 4, v1Faulty: 1, v1Total: 4), closeTo(17 / 70, 1e-12));
      // The two sides swapped give the other tail: 1 - P(none of the 4 faulty with v2) = 69/70.
      expect(fisherWorse(v2Faulty: 1, v2Total: 4, v1Faulty: 3, v1Total: 4), closeTo(69 / 70, 1e-12));
    });
    test("section 7's case: against 0 in 13, 20 wrong per 100 still passes, by exact computation", () {
      // All 20 faulty with v2: p = C(100,20) / C(113,20), computed exactly here.
      BigInt choose(int n, int k) =>
          List.generate(k, (i) => i).fold(BigInt.one, (p, i) => p * BigInt.from(n - i) ~/ BigInt.from(i + 1));
      final exact = choose(100, 20) / choose(113, 20);
      expect(exact, closeTo(0.0676062428, 1e-9));
      expect(fisherWorse(v2Faulty: 20, v2Total: 100, v1Faulty: 0, v1Total: 13), closeTo(exact, 1e-12));
      expect(exact, greaterThan(chanceLevel));
      final thirty = choose(100, 30) / choose(113, 30); // 0.0138: 30 per 100 would be called worse
      expect(fisherWorse(v2Faulty: 30, v2Total: 100, v1Faulty: 0, v1Total: 13), closeTo(thirty, 1e-12));
      expect(thirty, lessThan(chanceLevel));
    });
    test('a count is worse only with v2 higher and p under 0.05', () {
      CallTable side(String app, int faulty, int total) => CallTable(app, 'x')
        ..saved = total
        ..durationMs = 60000
        ..events.updateAll((f, _) => f == Fault.wrongDirection ? faulty : 0);
      expect(chanceTable(side('v1', 0, 13), side('v2', 30, 100)),
          contains('Wrong direction | v1 0 of 13 | v2 30 of 100 | p 0.0138 | worse'));
      expect(chanceTable(side('v1', 0, 13), side('v2', 20, 100)), contains('| p 0.0676 | not worse'));
      expect(chanceTable(side('v1', 5, 13), side('v2', 0, 100)), contains('| p 1.0000 | not worse'));
    });
  });

  test("section 7's worked case: 30 minutes, 96 saved utterances", () {
    final t = readV2(File('$dir/v2_worked_case.jsonl'), inputs: V2Inputs(replays: replaysOf('v2_worked_case')));
    expect((t.saved, t.lost, t.durationMs), (96, 4, 1800000));
    expect([for (final f in Fault.values) t.countLine(f)], [
      'Duplicate cards | 1 | 96 saved | 1.0 per 100',
      'Lost speech | 4 | 96 saved + 4 lost = 100 | 4.0 per 100',
      'Wrong direction | 0 | 96 saved | 0.0 per 100',
      'Cards for a sound that was not speech | 0 | 96 saved | 0.0 per 100',
      'Restarts without a network drop | 1 | 30.00 call minutes | 0.033 per minute (2.0 per hour)',
      'Utterances without voice | 2 | 96 saved | 2.1 per 100',
    ]);
  });

  test("the speed case: 20 sentences, 2 without voice, the p95 over the limit; the microphone gap's apart", () {
    final t = readV2(File('$dir/v2_speed.jsonl'));
    expect(t.heldByGap, ['s21', 's22']);
    expect(latencySpread(t.text), (median: 500, p95: 700));
    final voice = latencySpread(t.voice)!;
    expect(voice.median, 1300);
    expect(showMs(voice.p95), 'over the limit');
  });

  test("on a replay it gives the replay tool's own times, as P2e leaves them", () {
    final tmp = Directory.systemTemp.createTempSync('compare_replay_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    // Two bursts of tone in 6 s of silence, replayed through the stand-ins on the fake clock into a journal on disk.
    final pcm = Uint8List(6 * 32000);
    final d = ByteData.sublistView(pcm);
    for (final (from, to) in [(16000, 35200), (64000, 73600)]) {
      for (var i = from; i < to; i++) {
        d.setInt16(i * 2, (3000 * math.sin(i * 0.2)).round(), Endian.little);
      }
    }
    late File file;
    fakeAsync((async) {
      final clock = FakeClock(async);
      final journal = FileJournal.create(tmp, clock.wallNow);
      file = journal.file;
      unawaited(replay(pcm, clock: clock, journal: journal, recognizer: ScriptedRecognizer(const []),
          translator: DemoTranslator(const []), voice: DemoVoice()));
      async.elapse(const Duration(seconds: 30));
    });
    final call = CallRecord.read(file), t = readV2(file);
    expect(t.saved, 2);
    expect(latencySpread(t.text), replay_tool.spread(call, 'first_text_ms'));
    expect(latencySpread(t.voice), replay_tool.spread(call, 'first_audio_mixer_ms'));
    expect(t.text, everyElement(isNotNull));

    // The replay tool's worked case (replay_test.dart): 20 sentences, 2 without voice.
    final rows = [
      for (var i = 1; i <= 20; i++) ...[
        '{"type":"sentence","id":"s$i","lang":"en","heard_text":"Made-up sentence $i."}',
        '{"type":"sentence_update","id":"s$i","first_text_ms":${800 + i * 10}}',
        if (i != 7 && i != 15) '{"type":"sentence_update","id":"s$i","first_audio_mixer_ms":${1200 + i * 10}}',
        '{"type":"sentence_update","id":"s$i","state":"${i == 7 || i == 15 ? 'text_only' : 'played'}"}',
      ],
    ];
    final worked = File('${tmp.path}/worked.jsonl')..writeAsStringSync('${rows.join('\n')}\n');
    final w = readV2(worked);
    expect(latencySpread(w.text), (median: 900, p95: 990));
    expect(latencySpread(w.voice)!.median, 1310);
    expect(showMs(latencySpread(w.voice)!.p95), 'over the limit');
  });

  group("v1's rules", () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('compare_v1_'));
    tearDown(() => tmp.deleteSync(recursive: true));

    CallTable v1Of(List<String> rows) {
      final f = File('${tmp.path}/call.jsonl')..writeAsStringSync('${rows.join('\n')}\n');
      return readV1(f);
    }

    const start = '{"type":"session_start","started_at":"2026-12-04T10:00:00.000"}';
    const open = '{"type":"trace","timestamp":"2026-12-04T10:00:00.010","direction":"%","event":"connection",'
        '"reason":"start"}';
    String turn(String id, String dir, int at, String text, {String ms = '00.500'}) =>
        '{"id":"$id","timestamp":"2026-12-04T10:00:$ms","direction":"$dir","audio_start_ms":$at,'
        '"source_text":"$text","translated_text":"x","first_text_ms":100,"first_audio_mixer_ms":300}';

    test('one hearing saved once in each direction is one duplicate and at most one wrong direction', () {
      final t = v1Of([start, open.replaceAll('%', 'en_to_zh'), open.replaceAll('%', 'zh_to_en'),
          turn('t_1', 'zh_to_en', 800, 'Where is the train station', ms: '02.000'),
          turn('t_2', 'en_to_zh', 900, '火车站在哪里', ms: '02.003')]);
      expect((t.events[Fault.duplicate], t.events[Fault.wrongDirection]), (1, 1));
    });

    test("a mixed text counts in the language v2's own rule gives it; a tie counts as the saved direction", () {
      final t = v1Of([start, open.replaceAll('%', 'en_to_zh'), open.replaceAll('%', 'zh_to_en'),
          turn('t_1', 'en_to_zh', 1000, '我要买Microsoft Surface'), // 3 Han to 2 words: Mandarin, wrong
          turn('t_2', 'en_to_zh', 9000, 'Please call 王小明 tomorrow morning'), // 3 Han to 4 words: English
          turn('t_3', 'zh_to_en', 20000, '好 ok')]); // 1 to 1: the saved direction
      expect(t.items, contains('Wrong direction: t_1'));
      expect(t.events[Fault.wrongDirection], 1);
    });

    test('rows of the two connections less than a second apart are one moment, and only theirs', () {
      Map<String, Object?> row(String dir, String time) => {'direction': dir, 'timestamp': '2026-12-04T10:00:$time'};
      final m = moments([row('a', '57.993'), row('b', '58.010'), row('a', '59.500'), row('a', '59.900')]);
      expect(m.map((x) => x.length), [2, 1, 1]);
    });

    test("v1's latencies are put on the common zero: 550 ms are added", () {
      final t = v1Of([start, turn('t_1', 'en_to_zh', 1000, 'Hello there')]);
      expect(t.text, [650]);
      expect(t.voice, [850]);
    });
  });
}
