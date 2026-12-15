// P4a: tool/rehear.dart, section 7's second hearing of single sentences, on a fake recognizer only.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/store/files.dart';

import '../tool/compare.dart' as compare;
import '../tool/rehear.dart' as tool;

/// A fake non-realtime recognizer: it keeps each request (pin and clip length) and answers from [answers], by the
/// clip's first sample value, which the test writes into each place of the recording.
class FakeRehearer implements Rehearer {
  FakeRehearer(this.answers, {this.failOn});

  final Map<int, Map<Lang, String>> answers;
  final int? failOn;
  final List<(Lang, int, int)> heard = [];

  @override
  Future<String> rehear(Uint8List pcm16, {required Lang pinned}) async {
    final mark = ByteData.sublistView(pcm16).getInt16(0, Endian.little);
    heard.add((pinned, mark, pcm16.length ~/ 2));
    if (mark == failOn) throw StateError('the service did not answer (key sk-123456789012345678901234)');
    return answers[mark]?[pinned] ?? '';
  }
}

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('rehear_'));
  tearDown(() => tmp.deleteSync(recursive: true));

  /// A 30 s recording of silence in which the first sample of each place holds the place's number.
  File recording(Map<int, int> marks, {String name = 'call'}) {
    final pcm = Uint8List(30 * 16000 * 2);
    final d = ByteData.sublistView(pcm);
    marks.forEach((sample, mark) => d.setInt16(sample * 2, mark, Endian.little));
    return File('${tmp.path}/$name.wav')..writeAsBytesSync(wavBytes(pcm, 16000));
  }

  // A list names its call (P4a second round, point 8: a list that names none is refused).
  File list(List<(String, int, int)> places) => File('${tmp.path}/list.json')
    ..writeAsStringSync(jsonEncode({
      'call': 'call.jsonl',
      'sentences': [for (final (id, a, b) in places) {'id': id, 'start_sample': a, 'end_sample': b}],
    }));

  test('each listed sentence is cut from the recording and heard with the Mandarin pin, then the English pin',
      () async {
    final wav = recording({16000: 1, 96000: 2});
    final fake = FakeRehearer({
      1: {Lang.zh: '哪里可以停车', Lang.en: 'Where can I park'},
      2: {Lang.zh: 'Can I park here', Lang.en: 'Can I park here?'},
    });
    final out = '${tmp.path}/heard.json';
    final o = tool.parseArgs(['--wav', wav.path, '--list', list([('s1', 16000, 48000), ('s2', 96000, 128000)]).path,
        '--out', out]);
    expect(await tool.run(o, recognizer: fake), 0);
    expect(fake.heard, [(Lang.zh, 1, 32000), (Lang.en, 1, 32000), (Lang.zh, 2, 32000), (Lang.en, 2, 32000)]);
    final heard = jsonDecode(File(out).readAsStringSync()) as Map<String, Object?>;
    expect(heard['pins'], ['zh', 'en']);
    expect(heard['sentences'], [
      {'id': 's1', 'start_sample': 16000, 'end_sample': 48000, 'zh': '哪里可以停车', 'en': 'Where can I park'},
      {'id': 's2', 'start_sample': 96000, 'end_sample': 128000, 'zh': 'Can I park here', 'en': 'Can I park here?'},
    ]);
  });

  test('a place that runs past the end of the recording is not heard; it and a failed hearing are errors, not '
      '"nothing"', () async {
    final wav = recording({16000: 7, 470000: 9});
    final fake = FakeRehearer({}, failOn: 7);
    final out = '${tmp.path}/heard.json';
    final places = list([('s1', 16000, 48000), ('s2', 470000, 999999)]);
    await tool.run(tool.parseArgs(['--wav', wav.path, '--list', places.path, '--out', out]), recognizer: fake);
    expect(fake.heard, [(Lang.zh, 7, 32000)], reason: 's2 is not sent to the recognizer');
    final s = ((jsonDecode(File(out).readAsStringSync()) as Map<String, Object?>)['sentences'] as List<Object?>)
        .cast<Map<String, Object?>>();
    expect(s.first.containsKey('zh'), isFalse);
    expect(s.first['error'], isNot(contains('sk-123456789012345678901234')));
    expect((s.last.containsKey('zh'), s.last.containsKey('en')), (false, false));
    expect(s.last['error'], 'the place is not inside the recording (480000 samples)');
  });

  test('the real recognizer is refused without --live; the fake stand-in needs no flag', () {
    final base = ['--wav', 'a.wav', '--list', 'l.json', '--out', 'o.json'];
    expect(() => tool.parseArgs([...base, '--recognizer', 'qwen3-asr-flash']), throwsFormatException);
    expect(() => tool.parseArgs([...base, '--recognizer', 'paraformer']), throwsFormatException);
    expect(() => tool.parseArgs([...base, '--host', 'example.com']), throwsFormatException);
    expect(() => tool.parseArgs(base.sublist(2)), throwsFormatException);
    expect(tool.parseArgs(base)['recognizer'], isNull);
  });

  test("compare's list goes through rehear and back: the second hearing settles the call's disagreements", () async {
    const dir = 'test/fixtures/compare';
    final need = '${tmp.path}/need.json', out = '${tmp.path}/heard.json';
    final args = ['--v2', '$dir/v2_cross1.jsonl', '--replay', '$dir/v2_cross1_replay_1.jsonl'];
    final first = compare.compare([...args, '--rehear-list', need]);
    expect(first, contains('Not settled, wrong direction (no second hearing given): s2'));
    final places = ((jsonDecode(File(need).readAsStringSync()) as Map<String, Object?>)['sentences'] as List<Object?>)
        .cast<Map<String, Object?>>();
    expect([for (final p in places) p['id']], ['s1', 's2', 's4', 's5']);
    // The fake hears s2 and s4 as English with both pins, and s1 and s5 as Mandarin: s1 (saved as English, heard
    // as Mandarin by the replay) sides with the replay, s5 (re-heard) is not heard as English.
    final wav = recording({16000: 1, 96000: 2, 256000: 4, 336000: 5}, name: 'v2_cross1');
    final fake = FakeRehearer({
      1: {Lang.zh: '哪里可以停车', Lang.en: '哪里可以停车'},
      2: {Lang.zh: 'Can I park here', Lang.en: 'Can I park here?'},
      4: {Lang.zh: 'I will be right there', Lang.en: 'I will be right there.'},
      5: {Lang.zh: '我们走吧', Lang.en: '我们走吧'},
    });
    await tool.run(tool.parseArgs(['--wav', wav.path, '--list', need, '--out', out]), recognizer: fake);
    expect(fake.heard.length, 8);
    final made = jsonDecode(File(out).readAsStringSync()) as Map<String, Object?>;
    expect((made['call'], made['recording'], made['recognizer']), ('v2_cross1.jsonl', 'v2_cross1.wav', 'fake'));
    // P4a second round, point 9: the stand-in's file is no evidence (Codex: its two empty answers counted a card for
    // a sound that was not speech). The fake here stands for the real recognizer, so its file is marked as that one's.
    expect(
      () => compare.compare([...args, '--rehear', out]),
      throwsA(isFormatException.having((e) => e.message, 'message', contains('the stand-in hears nothing'))),
    );
    final real = File('${tmp.path}/heard_real.json')
      ..writeAsStringSync(jsonEncode({...made, 'recognizer': tool.liveRecognizer}));
    final second = compare.compare([...args, '--rehear', real.path]);
    expect(second, contains('Wrong direction | 3 | 5 saved | 60.0 per 100'));
    expect(second, contains('Wrong direction: s1, s2, s4'));
    expect(second, isNot(contains('Not settled')));
  });
}
