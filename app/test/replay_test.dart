import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/config/keys.dart';
import 'package:live_translator_2/demo/demo.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/store/journal.dart';

import '../tool/replay.dart' as tool;
import '../tool/replay_engine.dart';
import 'fakes/harness.dart' show FakeClock, FakeRecognizer, MemoryJournal;

/// The six synthetic clips of Live Translator 1's benchmark, read where they are: they are not
/// copied into this repository.
const _benchmark = 'live-translator/benchmark/audio/_generated/live-six-v27/manifest.json';
final File manifest = [File('../../$_benchmark'), File('../../../../$_benchmark')]
    .firstWhere((f) => f.existsSync(), orElse: () => File('../../$_benchmark'));

/// The stand-in translator, keeping every request it gets.
class _SeenTranslator extends DemoTranslator {
  _SeenTranslator(super.script, this.seen);

  final List<TranslationRequest>? seen;

  @override
  Stream<TranslationUpdate> translate(TranslationRequest request) {
    seen?.add(request);
    return super.translate(request);
  }
}

/// Replays [pcm] through the stand-ins on the fake clock; the journal of the call. The translator's requests go
/// to [seen].
CallRecord replayOnFakes(Uint8List pcm, List<ScriptLine> script,
    {Map<String, String> glossary = const {}, List<TranslationRequest>? seen}) {
  late CallRecord call;
  fakeAsync((async) {
    final journal = MemoryJournal();
    var done = false;
    unawaited(replay(pcm,
            clock: FakeClock(async),
            journal: journal,
            recognizer: ScriptedRecognizer(script),
            translator: _SeenTranslator([for (final l in script) DemoLine(l.lang, l.text, l.translation)], seen),
            voice: DemoVoice(),
            glossary: glossary)
        .then((_) => done = true));
    async.elapse(Duration(milliseconds: pcm.length ~/ 32 + 20000));
    expect(done, isTrue, reason: 'the replay stops by itself');
    expect(journal.finished, isTrue);
    expect(async.pendingTimers, isEmpty);
    call = journal.record;
  });
  return call;
}

/// A manifest like the benchmark's in [dir]: one clip of tone for each of [lengthsMs].
File toneManifest(Directory dir, List<int> lengthsMs) {
  final turns = <Map<String, Object?>>[];
  for (final (i, ms) in lengthsMs.indexed) {
    final pcm = Uint8List(ms * 32);
    final d = ByteData.sublistView(pcm);
    for (var n = 0; n < ms * 16; n++) {
      d.setInt16(n * 2, (3000 * math.sin(n * 0.2 + 1)).round(), Endian.little);
    }
    File(joinPath(dir.path, 'clip${i + 1}.wav')).writeAsBytesSync(wavBytes(pcm, 16000));
    turns.add({
      'file': 'clip${i + 1}.wav',
      'source': 'Clip ${i + 1}.',
      'source_language': 'en',
      'reference': '第${i + 1}段。',
      'speech_end_frame': ms * 16,
    });
  }
  return File(joinPath(dir.path, 'manifest.json'))..writeAsStringSync(jsonEncode({'turns': turns}));
}

void main() {
  test('the six benchmark clips replayed through the stand-ins give the expected journal', () {
    final (:pcm, :script) = readManifest(manifest);
    expect(script, hasLength(6));
    final call = replayOnFakes(pcm, script);

    expect(call.start['mode'], 'replay');
    expect(call.start['speedups'], {'early_translation': true, 'stable_ms': 300, 'voice_from_first_clause': true});
    // Clip 6 starts while the Chinese voice of clip 5 still plays and says the same words, so the
    // echo guard takes it for that voice heard back (Live Translator 1's rule) and makes no card.
    final echo = call.traces.singleWhere((t) => t['event'] == 'ignored');
    expect([echo['reason'], echo['heard_text'], echo['echo_of']], ['echo', script[5].text, 's5']);
    final kept = script.take(5).toList();
    expect((call.end!['sentences'], call.end!['reconnects']), (5, 0));
    final rows = call.sentences;
    expect(rows.map((s) => (s['heard_text'], s['lang'], s['translated_text'], s['state'])),
        [for (final l in kept) (l.text, l.lang.code, l.translation, 'played')]);
    var heardTo = 0;
    for (var i = 0; i < 5; i++) {
      final s = rows[i];
      final end = s['end_sample'] as int;
      expect((end - script[i].speechEnd!).abs(), lessThanOrEqualTo(500),
          reason: 'the stand-in heard the clip end its speech');
      // 400 ms of silence, heard in 100 ms frames, and the final pass's 50 ms.
      expect(s['heard_final_ms'] as int, inInclusiveRange(450, 550));
      expect(s['early_translation'], isTrue, reason: 'the live text was whole 300 ms before the final');
      expect(s['first_text_ms'] as int, greaterThan(s['heard_final_ms'] as int));
      expect((s['first_audio_mixer_ms'] as int) - (s['first_text_ms'] as int), 350,
          reason: 'one clause each, so its voice starts after the text, by the stand-in voice\'s 350 ms');
      final usage = s['usage'] as Map<String, Object?>;
      expect(usage['asr_audio_ms'], (end - heardTo) ~/ 16);
      heardTo = end;
      final characters = script[i].translation.runes.fold<int>(0, (n, r) => n + (isHan(r) ? 2 : 1));
      expect((usage['mt_requests'], usage['tts_requests'], usage['tts_chars']), (1, 1, characters));
    }
    final requests = call.traces.where((t) => t['event'] == 'translate_request').toList();
    expect(requests.map((t) => (t['early'], t['attempts'], t['outcome'])), List.filled(5, (true, 1, 'ok')));
    expect(call.traces.where((t) => t['event'] == 'early_translation').map((t) => t['reason']), ['echo'],
        reason: 'only the early translation started on the echo was dropped');

    // The timing table: one row per sentence, latencies from the journal.
    final csv = const LineSplitter().convert(tool.timingCsv(call));
    expect(csv.first, 'id,lang,heard_final_ms,first_text_ms,first_audio_mixer_ms,state,early,cost_cny,heard_text');
    expect(csv, hasLength(6));
    expect(csv[1], 's1,en,${rows[0]['heard_final_ms']},${rows[0]['first_text_ms']},${rows[0]['first_audio_mixer_ms']},'
        'played,yes,,Are we meeting at the station tomorrow afternoon?');
    final finals = [for (final s in rows) s['heard_final_ms'] as int]..sort();
    expect(tool.spread(call, 'heard_final_ms'), (median: finals[2], p95: finals[4]));
    expect(tool.timingText(call), contains('first_audio_mixer_ms: median'));
  }, skip: manifest.existsSync() ? false : 'the benchmark clips of Live Translator 1 are not on this computer');

  test('a bare recording: the stand-in recognizer finds its sentences by their sound', () {
    // Two bursts of tone (1.0-2.2 s and 4.0-4.6 s) in 6 s of silence.
    final pcm = Uint8List(6 * 32000);
    final d = ByteData.sublistView(pcm);
    for (final (from, to) in [(16000, 35200), (64000, 73600)]) {
      for (var i = from; i < to; i++) {
        d.setInt16(i * 2, (3000 * math.sin(i * 0.2)).round(), Endian.little);
      }
    }
    final call = replayOnFakes(pcm, const []);
    expect(call.sentences.map((s) => (s['heard_text'], s['start_sample'], s['end_sample'], s['state'])), [
      ('Sentence 1.', 16000, 35200, 'played'),
      ('Sentence 2.', 64000, 73600, 'played'),
    ]);
  });

  test('a recording that ends in speech: the replay waits for the last sentence and its long voice', () {
    // 1 s of silence, then 1 s of tone up to the last sample; the translation takes about 6.6 s to say.
    final pcm = Uint8List(2 * 32000);
    final d = ByteData.sublistView(pcm);
    for (var i = 16000; i < 32000; i++) {
      d.setInt16(i * 2, (3000 * math.sin(i * 0.2)).round(), Endian.little);
    }
    const translation = '我们下个月初需要再订一批货，请您尽快把新的报价单发给我们。';
    const line = ScriptLine('We need another batch early next month.', Lang.en, translation);
    final call = replayOnFakes(pcm, const [line]);
    expect(call.sentences.map((s) => (s['translated_text'], s['state'], s['reason'])), [(translation, 'played', null)]);
    expect(call.sentences.single['heard_final_ms'], 450, reason: 'the 400 ms end of sentence and the final pass');
  });

  test('a recognizer refused at its first connect: the replay returns once the Stop has finished, with its report', () {
    fakeAsync((async) {
      final journal = MemoryJournal();
      final recognizer = FakeRecognizer(const [])
        ..failConnects = 1000
        ..connectError = const Refusal('Arrearage: Access denied (fake).');
      SessionStatus? atReturn;
      unawaited(replay(Uint8List(10 * 32000), // ten seconds of PCM: the refusal comes long before its end
              clock: FakeClock(async),
              journal: journal,
              recognizer: recognizer,
              translator: DemoTranslator(const []),
              voice: DemoVoice())
          .then((s) => atReturn = s.status));
      async.elapse(const Duration(milliseconds: 500));
      expect(atReturn, SessionStatus.stopped, reason: 'returned, and only once the Stop the refusal began had ended');
      expect([recognizer.connectCalls, journal.finished], [1, true]);
      final call = journal.record;
      expect(call.end!['refusal'], 'Arrearage: Access denied (fake).');
      expect(const LineSplitter().convert(tool.timingCsv(call)), hasLength(1), reason: 'the report: no sentence');
      async.elapse(const Duration(seconds: 15));
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('a refusal after the recording has been fed: the replay returns once its Stop has finished, '
      'not after the end-of-sentence wait', () {
    fakeAsync((async) {
      final journal = MemoryJournal();
      final recognizer = FakeRecognizer(const [])
        ..connectDelay = const Duration(milliseconds: 200)
        ..failConnects = 1000
        ..connectError = const Refusal('Arrearage: Access denied (fake).');
      SessionStatus? atReturn;
      unawaited(replay(Uint8List(100 * 32), // 100 ms of PCM: fed by the first frame, the refusal comes at 200 ms
              clock: FakeClock(async),
              journal: journal,
              recognizer: recognizer,
              translator: DemoTranslator(const []),
              voice: DemoVoice(),
              eosMs: 6000)
          .then((s) => atReturn = s.status));
      async.elapse(const Duration(milliseconds: 500));
      expect(atReturn, SessionStatus.stopped, reason: 'returned at the Stop, not at 7,700 ms');
      expect(journal.record.end!['refusal'], 'Arrearage: Access denied (fake).');
      async.elapse(const Duration(seconds: 15));
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('the command gives the last sentence the chosen end-of-sentence wait before it stops the replay', () {
    final dir = Directory.systemTemp.createTempSync('lt2_replay_');
    addTearDown(() => dir.deleteSync(recursive: true));
    // 1 s of silence, then 1 s of tone up to the last sample.
    final pcm = Uint8List(2 * 32000);
    final d = ByteData.sublistView(pcm);
    for (var i = 16000; i < 32000; i++) {
      d.setInt16(i * 2, (3000 * math.sin(i * 0.2)).round(), Endian.little);
    }
    final wav = File(joinPath(dir.path, 'speech.wav'))..writeAsBytesSync(wavBytes(pcm, 16000));
    for (final eos in [6000, 400]) {
      fakeAsync((async) {
        final options = tool.parseArgs(['--wav', wav.path, '--eos-ms', '$eos', '--out', joinPath(dir.path, 'out$eos')]);
        Session? session;
        unawaited(tool.run(options, root: dir, clock: FakeClock(async)).then((s) => session = s));
        async.elapse(const Duration(minutes: 1));
        final call = CallRecord.read((session!.journal as FileJournal).file);
        expect(call.sentences.map((s) => (s['state'], s['reason'], s['heard_final_ms'])), [('played', null, eos + 50)],
            reason: 'end of sentence $eos ms');
        expect(async.pendingTimers, isEmpty);
      });
    }
  });

  // Last corrections, R-C.
  group('The wait after the recording', () {
    /// Replays [pcm] with [script] and the end-of-sentence wait [eos]; the call's journal, and when it stopped.
    (CallRecord, int) replayed(Uint8List pcm, List<ScriptLine> script, int eos) {
      late (CallRecord, int) out;
      fakeAsync((async) {
        final clock = FakeClock(async), journal = MemoryJournal();
        var stoppedAt = -1;
        unawaited(replay(pcm,
                clock: clock,
                journal: journal,
                recognizer: ScriptedRecognizer(script, eosMs: eos),
                translator: DemoTranslator([for (final l in script) DemoLine(l.lang, l.text, l.translation)]),
                voice: DemoVoice(),
                eosMs: eos)
            .then((_) => stoppedAt = clock.nowMs));
        async.elapse(const Duration(minutes: 3));
        out = (journal.record, stoppedAt);
      });
      return out;
    }

    test('waits for the end of sentence with at most the recognizers own cap of 6 s', () {
      final (_, stoppedAt) = replayed(Uint8List(2 * 32000), const [], 60000); // 2 s of silence
      expect(stoppedAt, inInclusiveRange(2000 + 7600, 2000 + 7600 + 200), reason: '6 s and 1.6 s after the recording');
    });

    test('counts its 15 s of settling from after the end-of-sentence wait', () {
      // 1 s of silence, then 1 s of tone up to the last sample; the final comes at 8.05 s, its voice takes about 10 s.
      final pcm = Uint8List(2 * 32000);
      final d = ByteData.sublistView(pcm);
      for (var i = 16000; i < 32000; i++) {
        d.setInt16(i * 2, (3000 * math.sin(i * 0.2)).round(), Endian.little);
      }
      const translation = '我们下个月初需要再订一批货，请您尽快把新的报价单和样品的照片一起发给我们，谢谢您的帮助。';
      const line = ScriptLine('We need another batch early next month, with the new prices.', Lang.en, translation);
      final (call, _) = replayed(pcm, const [line], 6000);
      expect(call.sentences.map((s) => (s['state'], s['reason'])), [('played', null)]);
    });
  });

  test('a journal that gave lines up but wrote its last ones: the command says how many, not "null"', () {
    final dir = Directory.systemTemp.createTempSync('lt2_replay_');
    addTearDown(() => dir.deleteSync(recursive: true));
    var full = true;
    final j = FileJournal(dir, 'session_gaps', ops: FileOps(pause: (_) {}, beforeAttempt: (_) {
      if (full) throw const FileSystemException('disk full (fake)');
    }));
    for (var i = 0; i < 1003; i++) {
      j.append({'type': 'trace', 'event': 'filler', 'n': i});
    }
    full = false;
    j
      ..append({'type': 'session_end', 'duration_ms': 3000})
      ..finish();
    expect([j.droppedLines, j.pendingLines, j.lastError], [3, 0, null]);
    final err = _Text(), out = _Text();
    expect(IOOverrides.runZoned(() => tool.report(j), stdout: () => out, stderr: () => err), 74);
    expect(err.text.toString(),
        '3 lines of the journal are not on disk (3 lines given up): the timings are incomplete.\n');
  });

  test('clips joined with a pattern of pauses and repeated up to a chosen length', () {
    final dir = Directory.systemTemp.createTempSync('lt2_replay_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final clips = toneManifest(dir, const [500, 800, 300]);
    // 1 s of lead; then clip, pause, clip, pause... with the pauses 2 s and 120 s in turn, the
    // clips again from the first while a whole clip still fits, and silence up to 5 minutes.
    final (:pcm, :script) = readManifest(clips, pausesMs: const [2000, 120000], lengthMs: 300000);
    expect(pcm.length, 300000 * 32, reason: 'the recording is the chosen length');
    const starts = [1000, 3500, 124300, 126600, 247100, 249900]; // ms
    const lengths = [500, 800, 300, 500, 800, 300];
    expect(script.map((l) => l.text), ['Clip 1.', 'Clip 2.', 'Clip 3.', 'Clip 1.', 'Clip 2.', 'Clip 3.']);
    expect(script.map((l) => l.speechEnd), [for (var i = 0; i < 6; i++) (starts[i] + lengths[i]) * 16]);
    final d = ByteData.sublistView(pcm);
    int level(int ms) {
      var sum = 0;
      for (var n = ms * 16; n < ms * 16 + 160; n++) {
        sum += d.getInt16(n * 2, Endian.little).abs();
      }
      return sum ~/ 160;
    }

    for (var i = 0; i < 6; i++) {
      final (from, to) = (starts[i], starts[i] + lengths[i]);
      expect([level(from - 10), level(from) > 1000, level(to - 10) > 1000, level(to)], [0, true, true, 0],
          reason: 'clip ${i + 1} lies from $from to $to ms');
    }
    // One value is the pause after every clip, and without a length the clips play once.
    final once = readManifest(clips, pausesMs: const [6000]);
    expect(once.script.map((l) => l.speechEnd), [1500 * 16, 8300 * 16, 14600 * 16]);
    expect(once.pcm.length, (1000 + 500 + 6000 + 800 + 6000 + 300 + 6000) * 32);
    expect(() => readManifest(clips, pausesMs: const [120001]), throwsFormatException, reason: 'two minutes at most');
    expect(() => readManifest(clips, pausesMs: const []), throwsFormatException);

    // The long recording replays: every clip is heard where it lies, also after a 2-minute pause.
    final call = replayOnFakes(pcm, script);
    expect(call.sentences.map((s) => (s['heard_text'], s['start_sample'], s['end_sample'], s['state'])), [
      for (var i = 0; i < 6; i++) ('Clip ${i % 3 + 1}.', starts[i] * 16, (starts[i] + lengths[i]) * 16, 'played'),
    ]);

    // The tool's options for them.
    final o = tool.parseArgs(['--manifest', 'm.json', '--pause-ms', '6000,30000,120000', '--length-s', '1200']);
    expect([tool.pausesOf(o), tool.lengthMsOf(o)], [[6000, 30000, 120000], 1200000]);
    final plain = tool.parseArgs(['--manifest', 'm.json']);
    expect([tool.pausesOf(plain), tool.lengthMsOf(plain)], [[1500], null], reason: 'as before: 1.5 s, once');
    for (final bad in [
      ['--manifest', 'm.json', '--pause-ms', '120001'],
      ['--manifest', 'm.json', '--pause-ms', '6000,x'],
      ['--manifest', 'm.json', '--length-s', '0'],
      ['--wav', 'a.wav', '--pause-ms', '6000'],
      ['--wav', 'a.wav', '--length-s', '60'],
    ]) {
      expect(() => tool.parseArgs(bad), throwsFormatException, reason: '$bad');
    }
  });

  test("a manifest may name a clip by an absolute path, as P1b-4's 36 turns name v1's six", () {
    final dir = Directory.systemTemp.createTempSync('lt2_replay_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final other = Directory(joinPath(dir.path, 'other'))..createSync();
    final near = toneManifest(dir, const [500]), far = toneManifest(other, const [800]);
    final turns = [
      ...(jsonDecode(near.readAsStringSync())['turns'] as List<Object?>),
      for (final t in (jsonDecode(far.readAsStringSync())['turns'] as List<Object?>).cast<Map<String, Object?>>())
        {...t, 'file': joinPath(other.absolute.path, t['file'] as String)},
    ];
    final both = File(joinPath(dir.path, 'both.json'))..writeAsStringSync(jsonEncode({'turns': turns}));
    final (:pcm, :script) = readManifest(both, pausesMs: const [6000]);
    expect(pcm.length, (1000 + 500 + 6000 + 800 + 6000) * 32,
        reason: 'both clips read, the second from the other folder');
    expect(script.map((l) => l.speechEnd), [1500 * 16, 8300 * 16]);
  });

  test('the tool refuses model ids without --live, and needs one recording', () {
    expect(tool.parseArgs(['--manifest', 'm.json'])['manifest'], 'm.json');
    expect(() => tool.parseArgs(['--manifest', 'm.json', '--translator', 'qwen-mt-lite']),
        throwsA(isA<FormatException>().having((e) => e.message, 'message', contains('--live'))));
    expect(tool.parseArgs(['--wav', 'a.wav', '--voice', 'qwen3-tts-flash-realtime', '--live'])['voice'],
        'qwen3-tts-flash-realtime');
    expect(() => tool.parseArgs(['--wav', 'a.wav', '--manifest', 'm.json']), throwsFormatException);
    expect(() => tool.parseArgs([]), throwsFormatException);
    expect(() => tool.parseArgs(['--out']), throwsFormatException);
  });

  test("--host takes classic, workspace or a host of Alibaba's, never another: the key and the audio go there", () {
    List<String> args(String host) =>
        ['--wav', 'a.wav', '--recognizer', 'qwen3-asr-flash-realtime', '--live', '--host', host];
    for (final host in ['classic', 'workspace', 'dashscope.aliyuncs.com', 'ws-made-up.cn-beijing.maas.aliyuncs.com']) {
      expect(tool.parseArgs(args(host))['host'], host);
    }
    for (final host in ['example.invalid', 'aliyuncs.com.example.invalid', 'example.invalid/x.aliyuncs.com',
        'example.invalid#.aliyuncs.com', 'aliyuncs.com', '']) {
      expect(() => tool.parseArgs(args(host)), throwsFormatException, reason: host);
    }
    // Last corrections, R-A: only Model Studio's hosts, not Alibaba storage or another customer's service.
    for (final host in ['dashscope-intl.aliyuncs.com', 'ws-1.cn-beijing.maas.aliyuncs.com']) {
      expect(tool.parseArgs(args(host))['host'], host);
    }
    for (final host in ['oss-cn-beijing.aliyuncs.com', 'x.fc.aliyuncs.com', 'pai-eas.cn-beijing.aliyuncs.com']) {
      expect(() => tool.parseArgs(args(host)), throwsA(isA<FormatException>()
          .having((e) => e.message, 'message', contains('Model Studio'))), reason: host);
    }
  });

  test('the command fails when the journal could not be written to its end: its timings are incomplete', () {
    final dir = Directory.systemTemp.createTempSync('lt2_replay_');
    addTearDown(() => dir.deleteSync(recursive: true));
    var full = false;
    final ops = FileOps(
        pause: (_) {},
        beforeAttempt: (_) {
          if (full) throw const FileSystemException('disk full (fake)');
        });
    FileJournal call(String id, {required bool fills}) {
      final j = FileJournal(dir, id, ops: ops);
      j.append({'type': 'session_start', 'mode': 'replay'});
      full = fills;
      j.append({'type': 'sentence', 'id': 's1', 'lang': 'en', 'heard_text': 'Made-up.', 'heard_final_ms': 450});
      j.append({'type': 'sentence_update', 'id': 's1', 'state': 'played'});
      j.append({'type': 'session_end', 'duration_ms': 3000});
      j.finish();
      full = false;
      return j;
    }

    expect(tool.report(call('session_whole', fills: false)), 0);
    final cut = call('session_cut', fills: true);
    expect(cut.pendingLines, 3);
    expect(tool.report(cut), isNot(0), reason: 'the table holds only what reached the disk');
    expect(File(joinPath(dir.path, 'session_cut_timing.csv')).existsSync(), isTrue, reason: 'still written');
  });

  test('the timing table quotes a text with a comma', () {
    final call = CallRecord.fold('c', [
      jsonEncode({'type': 'sentence', 'id': 's1', 'lang': 'en', 'heard_text': 'Yes, "now"', 'heard_final_ms': 500}),
    ]);
    expect(tool.timingCsv(call).split('\n')[1], 's1,en,500,,,,no,,"Yes, ""now"""');
    expect(tool.spread(call, 'first_text_ms'), (median: overLimit, p95: overLimit), reason: 'no text, no Stop mark');
  });

  test('every sentence counts: one that ended without translation or voice is over the limit, unless Stop cut it', () {
    String row(Map<String, Object?> fields) => jsonEncode(fields);
    List<String> sentence(int i, {int? text, int? voice, required String state, String? reason}) => [
          row({'type': 'sentence', 'id': 's$i', 'lang': 'en', 'heard_text': 'Made-up sentence $i.'}),
          if (text != null) row({'type': 'sentence_update', 'id': 's$i', 'first_text_ms': text}),
          if (voice != null) row({'type': 'sentence_update', 'id': 's$i', 'first_audio_mixer_ms': voice}),
          row({'type': 'sentence_update', 'id': 's$i', 'state': state, 'reason': ?reason}),
        ];
    // The plan's worked case (README section 6): 20 sentences, 2 of them without voice. Text comes after
    // 810 to 1000 ms. The 18 voices start after 1210 to 1400 ms: the 10th of the 20 is 1310 ms, and the 19th is
    // one of the two without voice.
    final worked = [
      for (var i = 1; i <= 20; i++)
        ...(i == 7 || i == 15
            ? sentence(i, text: 800 + i * 10, state: 'text_only', reason: 'voice_timeout')
            : sentence(i, text: 800 + i * 10, voice: 1200 + i * 10, state: 'played')),
    ];
    var call = CallRecord.fold('c', worked);
    expect(tool.spread(call, 'first_text_ms'), (median: 900, p95: 990));
    final voice = tool.spread(call, 'first_audio_mixer_ms')!;
    expect(voice.median, 1310);
    expect(voice.p95, greaterThan(1000000), reason: 'over any limit');
    expect(tool.timingText(call), contains('first_audio_mixer_ms: median 1310, p95 over the limit'));

    // Stop cut two more, one before its translation and one before its voice: they are left out, as before.
    call = CallRecord.fold('c', [
      ...worked,
      ...sentence(21, state: 'not_translated', reason: 'stopped'),
      ...sentence(22, text: 700, state: 'text_only', reason: 'stopped'),
    ]);
    expect(tool.spread(call, 'first_audio_mixer_ms'), voice);
    expect(tool.spread(call, 'first_text_ms'), (median: 900, p95: 990), reason: '21 texts, the one of 700 ms too');

    // A sentence that ended without translation has neither text nor voice.
    call = CallRecord.fold('c', [
      ...sentence(1, text: 800, voice: 1200, state: 'played'),
      ...sentence(2, text: 900, voice: 1300, state: 'played'),
      ...sentence(3, state: 'not_translated', reason: 'translator_timeout'),
    ]);
    expect(tool.timingText(call), contains('first_text_ms: median 900, p95 over the limit'));
    expect(tool.timingText(call), contains('first_audio_mixer_ms: median 1300, p95 over the limit'));

    // A journal cut by a crash: the sentence has no final state. A time it already had is counted; a time it never
    // got is over the limit, as the rule says: only Stop excuses a missing time.
    call = CallRecord.fold('c', [
      row({'type': 'sentence', 'id': 's1', 'lang': 'en', 'heard_text': 'Made-up sentence 1.'}),
      row({'type': 'sentence_update', 'id': 's1', 'first_text_ms': 850}),
    ]);
    expect(tool.spread(call, 'first_text_ms'), (median: 850, p95: 850));
    expect(tool.spread(call, 'first_audio_mixer_ms'), (median: overLimit, p95: overLimit));
  });

  test('the replay takes the glossary: the tool reads it from a file, and every translation request carries it', () {
    final dir = Directory.systemTemp.createTempSync('lt2_replay_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File(joinPath(dir.path, 'terms.json'))
      ..writeAsStringSync(jsonEncode({
        'phrases': {'Riverside Library': '河畔图书馆', 'Lantern Festival': '元宵节'},
      }));
    final glossary = tool.glossaryOf(tool.parseArgs(['--wav', 'a.wav', '--glossary', file.path]), dir);
    expect(glossary, {'Riverside Library': '河畔图书馆', 'Lantern Festival': '元宵节'});
    // Without the option it is the app's own glossary.json at the repository root; none is no glossary.
    expect(tool.glossaryOf(tool.parseArgs(['--wav', 'a.wav']), dir), isEmpty);
    File(joinPath(dir.path, 'glossary.json')).writeAsStringSync(jsonEncode({'phrases': {'Green Valley Park': '绿谷公园'}}));
    expect(tool.glossaryOf(tool.parseArgs(['--wav', 'a.wav']), dir), {'Green Valley Park': '绿谷公园'});
    expect(() => tool.glossaryOf({'glossary': joinPath(dir.path, 'missing.json')}, dir), throwsFormatException);

    // Two bursts of tone (1.0-2.2 s and 4.0-4.6 s) in 6 s of silence: two sentences.
    final pcm = Uint8List(6 * 32000);
    final d = ByteData.sublistView(pcm);
    for (final (from, to) in [(16000, 35200), (64000, 73600)]) {
      for (var i = from; i < to; i++) {
        d.setInt16(i * 2, (3000 * math.sin(i * 0.2)).round(), Endian.little);
      }
    }
    final seen = <TranslationRequest>[];
    final call = replayOnFakes(pcm, const [], glossary: glossary, seen: seen);
    expect(call.sentences, hasLength(2));
    expect(seen.length, greaterThanOrEqualTo(2));
    expect(seen.map((r) => r.glossary), everyElement(glossary));
  });

  test("--keys names the one keys file: it must exist, and Live Translator 1's key is never taken in its place", () {
    // Made-up keys in a temporary folder: the repository root and Live Translator 1's folder beside it.
    final base = Directory.systemTemp.createTempSync('lt2_replay_');
    addTearDown(() => base.deleteSync(recursive: true));
    final root = Directory(joinPath(base.path, 'live-translator-2'))..createSync();
    File(joinPath(Directory(joinPath(base.path, 'live-translator')).path, 'keys.local.json'))
      ..createSync(recursive: true)
      ..writeAsStringSync(jsonEncode({'dashscope_api_key': 'sk-made-up-first-app'}));
    final named = File(joinPath(root.path, 'named.json'))
      ..writeAsStringSync(jsonEncode({'dashscope_api_key': 'sk-made-up-named'}));
    final empty = File(joinPath(root.path, 'empty.json'))..writeAsStringSync('{}');
    final missing = joinPath(root.path, 'misspelled.json');

    expect(tool.keysOf({}, root).source, KeySource.liveTranslator1, reason: 'without --keys, as in the app');
    expect(tool.keysOf({'keys': named.path}, root).apiKey, 'sk-made-up-named');
    expect(tool.keysOf({'keys': empty.path}, root).hasKey, isFalse);
    expect(() => tool.keysOf({'keys': missing}, root), throwsFormatException);
  });

  test('the command itself carries the glossary of its option into the replayed call', () {
    final dir = Directory.systemTemp.createTempSync('lt2_replay_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final terms = File(joinPath(dir.path, 'terms.json'))
      ..writeAsStringSync(jsonEncode({
        'phrases': {'Riverside Library': '河畔图书馆'},
      }));
    final clips = toneManifest(dir, const [500, 800]);
    final options =
        tool.parseArgs(['--manifest', clips.path, '--glossary', terms.path, '--out', joinPath(dir.path, 'out')]);
    fakeAsync((async) {
      Session? session;
      unawaited(tool.run(options, root: dir, clock: FakeClock(async)).then((s) => session = s));
      async.elapse(const Duration(minutes: 2));
      expect(session, isNotNull, reason: 'the command ends by itself');
      expect(session!.glossary, {'Riverside Library': '河畔图书馆'});
      expect(async.pendingTimers, isEmpty);
    });
  });
}

/// A standard stream that keeps what is written to it.
class _Text implements Stdout {
  final StringBuffer text = StringBuffer();

  @override
  void write(Object? object) => text.write(object);

  @override
  void writeln([Object? object = '']) => text.writeln(object);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
