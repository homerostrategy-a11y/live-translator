import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/audio/mixer.dart';
import 'package:live_translator_2/config/keys.dart';
import 'package:live_translator_2/config/paths.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/acoustic_speaker.dart';
import 'package:live_translator_2/pipeline/clock.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/speaker_id.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/turns.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/store/export.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/store/history.dart';
import 'package:live_translator_2/store/journal.dart';
import 'package:live_translator_2/ui/app.dart';
import 'package:live_translator_2/ui/controller.dart';
import 'package:live_translator_2/ui/history_view.dart';
import 'package:live_translator_2/ui/settings_view.dart';

import 'app_smoke_test.dart' show wait;
import 'call_state_widget_test.dart' show TesterClock;
import 'fakes/harness.dart';

class _LockedDrop implements File {
  _LockedDrop(this.file);
  final File file;
  @override
  String get path => file.path;
  @override
  bool existsSync() => file.existsSync();
  @override
  String readAsStringSync({Encoding encoding = utf8}) => file.readAsStringSync(encoding: encoding);
  @override
  void deleteSync({bool recursive = false}) => throw const FileSystemException('locked');
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Locks extends FileOps {
  _Locks() : super(pause: (_) => fail('no sleep'));
  int attempts = 0, failures = 0;
  bool indexLocked = false;

  @override
  void writeAtomic(File target, List<int> bytes, {bool once = false}) {
    if (indexLocked && target.path.endsWith('history.json')) throw const FileSystemException('index');
    if (target.path.endsWith('.wav')) {
      expect(once, isTrue);
      if (++attempts <= failures) throw const FileSystemException('clip');
    }
    super.writeAtomic(target, bytes, once: once);
  }
}

class _Cues implements SpeakerEmbedder {
  final requests = <int>[];
  final pending = Completer<SpeakerCue?>();
  final cues = <SpeakerCue>[];
  @override
  Future<SpeakerCue?> extract(Uint8List pcm16k) {
    requests.add(pcm16k.length);
    return cues.isEmpty ? pending.future : Future.value(cues.removeAt(0));
  }
}

Uint8List _tone(double hz, {double phase = 0, double? second, bool harmonics = false}) {
  final d = ByteData(32000);
  for (var i = 0; i < 16000; i++) {
    final t = i * 2 * math.pi / 16000;
    double source(double f) => math.sin(f * t + phase) +
        (harmonics ? .4 * math.sin(2 * f * t + phase) + .2 * math.sin(3 * f * t + phase) : 0);
    final v = source(hz) + (second == null ? 0 : source(second));
    d.setInt16(i * 2, (v * 8500).round(), Endian.little);
  }
  return d.buffer.asUint8List();
}

double _dot(List<double> a, List<double> b) =>
    List.generate(a.length, (i) => a[i] * b[i]).reduce((x, y) => x + y);

SpeakerCue _cue(List<double> v, {int ms = 1200, double overlap = 0}) =>
    SpeakerCue(embedding: v, voicedMs: ms, overlapProb: overlap);

Sentence _place(TurnBook book, int i, {Lang lang = Lang.zh, String? speaker}) {
  final s = Sentence(id: book.nextSentenceId(), lang: lang, heard: 'Word $i', startSample: i * 16000,
      endSample: i * 16000 + 14000, speechEndMs: 875 + i * 1000)..speakerId = speaker;
  book.place(s);
  return s;
}

FileJournal _saved(Directory dir, {String id = 'session_saved', String heard = '发票'}) {
  final j = FileJournal(dir, id);
  j.append({'type': 'session_start', 'mode': 'offline_demo', 'started_at': '2026-12-10T09:20:00',
      'recording': j.startRecording(16000)});
  j.recordAudio(Uint8List(640));
  j.append({'type': 'sentence', 'id': 's1', 'turn_id': 't1', 'heard_text': 'Station', 'lang': 'en',
      'voice_wav': j.saveWav('s1_voice', Uint8List(64), 24000), 'start_sample': 0, 'end_sample': 320});
  j.append({'type': 'sentence', 'id': 's2', 'turn_id': 't2', 'heard_text': heard, 'lang': 'zh',
      'detected_lang': 'zh', 'speaker': 2, 'translated_text': 'Invoice', 'figures': {'verdict': 'differ'}});
  j.append({'type': 'sentence_update', 'id': 's2', 'speaker_id': 'spk_2', 'speaker_label': 'Speaker B',
      'overlap': true});
  j.append({'type': 'speaker_rename', 'speaker_id': 'spk_2', 'speaker_label': 'Lin'});
  j.append({'type': 'trace', 'event': 'connection', 'state': 'closed'});
  j.append({'type': 'session_end', 'ended_at': '2026-12-10T09:21:02', 'duration_ms': 62000, 'cost_cny': .37});
  j.finish();
  return j;
}

void main() {
  late Directory root, dir;
  late AppPaths paths;
  setUp(() {
    root = Directory.systemTemp.createTempSync('lt2_synthetic_');
    dir = Directory(joinPath(root.path, 'out'))..createSync();
    paths = AppPaths.inFolder(root, dir);
  });
  tearDown(() => root.deleteSync(recursive: true));

  test('list and background scan skip open journals and do not rewrite the index during capture', () async {
    final saved = _saved(dir), history = HistoryIndex(dir);
    final c = AppController(paths: paths, windows: true);
    addTearDown(c.dispose);
    final original = history.file.readAsBytesSync();
    final live = FileJournal(dir, 'session_writing')..append({'type': 'session_start'});
    expect(history.list(skipCallId: saved.callId), isEmpty);
    expect(history.list().single.id, saved.callId);
    expect((await c.listCallsAsync()).single.id, saved.callId);
    final visible = await c.listCallsAsync();
    expect((await c.searchTextFor(visible))[saved.callId], contains('invoice'));
    expect((await c.readSavedCall(saved.callId))!.sentences.last['speaker_label'], 'Lin');
    expect(await c.readSavedCall(live.callId), isNull);
    expect(history.load(live.callId), isNull);
    expect(history.file.readAsBytesSync(), original);
    live.finish();
    expect(history.list(), hasLength(2));
  });

  test('index lock leaves every file intact, including the export and both kinds of audio', () {
    final j = _saved(dir), ops = _Locks()..indexLocked = true;
    final index = HistoryIndex(dir, ops: ops);
    final files = [index.file, j.file, j.recordingFile, File(joinPath(dir.path, 'session_saved.md')),
        File(joinPath(j.audioDir.path, 's1_voice.wav'))];
    final before = files.map((f) => f.readAsBytesSync()).toList();
    expect(() => index.delete(j.callId), throwsA(isA<FileSystemException>()));
    expect(files.map((f) => f.readAsBytesSync()), before);
  });

  test('640 byte packets are copied, batched at ten, and the tail is included in the RIFF sizes', () {
    final f = File(joinPath(dir.path, 'mic.wav')), packet = Uint8List(640);
    final w = WavWriter(f, 16000)..open();
    for (var i = 1; i <= 13; i++) {
      packet.fillRange(0, 640, i);
      w.add(packet);
      expect(w.bytes, i * 640);
      expect(f.lengthSync(), i < 10 ? 44 : 6444);
    }
    w.close();
    final raw = f.readAsBytesSync(), head = ByteData.sublistView(raw);
    expect(ascii.decode(raw.take(4).toList()), 'RIFF');
    expect((raw.length, head.getUint32(4, Endian.little), head.getUint32(40, Endian.little)), (8364, 8356, 8320));
    expect(readWav(raw)!.pcm16, List.generate(8320, (i) => 1 + i ~/ 640));
  });

  for (final finishEarly in [false, true]) {
    test('voice retries twice off the live path and publishes only a saved WAV, early Stop $finishEarly', () {
      fakeAsync((a) {
        final ops = _Locks()..failures = 2;
        final j = FileJournal(dir, 'session_defer', ops: ops);
        j.append({'type': 'sentence', 'id': 's1'});
        j.saveWav('s1_voice', Uint8List.fromList([9, 1]), 24000);
        a.elapse(const Duration(milliseconds: 249));
        expect(ops.attempts, 1);
        if (!finishEarly) {
          a.elapse(const Duration(milliseconds: 250));
          expect(ops.attempts, 2);
          a.elapse(const Duration(milliseconds: 1));
          expect(ops.attempts, 3);
        }
        j.finish();
        expect([a.pendingTimers, ops.attempts, j.audioError], [isEmpty, 3, null]);
        final path = CallRecord.read(j.file).sentences.single['voice_wav'];
        expect(path, 'session_defer_audio/s1_voice.wav');
        expect(readWav(File(HistoryIndex(dir).audioPath(path as String)).readAsBytesSync())!.pcm16, [9, 1]);
      });
    });
  }

  test('at most 16 retries are pending and permanent failures remain visible', () => fakeAsync((a) {
    final ops = _Locks()..failures = 100;
    final j = FileJournal(dir, 'session_limit', ops: ops)..append({'type': 'session_start'});
    for (var i = 0; i < 17; i++) {
      j.saveWav('s${i}_voice', Uint8List(640), 24000);
    }
    a.elapse(const Duration(seconds: 1));
    expect(ops.attempts, 17 + 16 * 2);
    expect(j.audioError, contains('Audio write failed'));
    j.finish();
    expect(a.pendingTimers, isEmpty);
  }));

  test('the first glossary backup survives reloads and a successful save clears the warning', () {
    paths.glossary.writeAsStringSync('{"phrases":');
    final c = AppController(paths: paths, windows: true);
    addTearDown(c.dispose);
    expect(c.error, 'Glossary file could not be read; backed up before starting empty.');
    expect(c.glossaryStore.lastError, c.error);
    expect(c.glossary, isEmpty);
    final backup = File('${paths.glossary.path}.corrupt');
    expect(backup.readAsStringSync(), '{"phrases":');
    c.glossaryStore.load();
    expect(c.saveGlossary({'one': '一'}), isNull);
    expect([c.glossaryStore.lastError, c.error, backup.readAsStringSync()], [null, null, '{"phrases":']);
  });

  test('a persistent USB drop cannot replace later edits until its contents change', () {
    final drop = File(joinPath(root.path, 'drop.json'))..writeAsStringSync('{"dashscope_api_key":"fake-one"}');
    KeyStore start() => KeyStore(File(joinPath(root.path, 'profile.json')), dropFile: _LockedDrop(drop));
    final first = start();
    expect(first.importDropped(), isTrue);
    first.save('fake-edited');
    final again = start();
    expect([again.importDropped(), again.load().apiKey, again.lastError],
        [false, 'fake-edited', KeyStore.dropNotDeleted]);
    drop.writeAsStringSync('{"dashscope_api_key":"fake-two"}');
    final next = start();
    expect([next.importDropped(), next.load().apiKey], [true, 'fake-two']);
  });

  test('a failed glossary backup prevents replacing the original', () {
    paths.glossary.writeAsStringSync('broken');
    final ops = FileOps(pause: (_) {}, beforeAttempt: (_) => throw const FileSystemException('full'));
    final store = GlossaryStore(paths.glossary, ops: ops);
    expect(store.load(), isEmpty);
    expect(store.lastError, contains('left in place'));
    expect(() => store.save({'term': '词'}), throwsA(isA<FileSystemException>()));
    expect(paths.glossary.readAsStringSync(), 'broken');
  });

  test('detection defaults on and survives a settings round trip independently of recording', () {
    expect(AppSettings.fromJson({}).detectSpeakers, isTrue);
    final s = const AppSettings().copyWith(detectSpeakers: false).copyWith(saveSourceAudio: true);
    expect(s.toJson()['detect_speakers'], isFalse);
    expect(AppSettings.fromJson(s.toJson()).detectSpeakers, isFalse);
  });

  testWidgets('Audio switch disables extraction on the next live conversation', (tester) async {
    final clock = TesterClock(tester);
    final c = AppController(paths: paths, clock: clock, windows: true, backend: FakeAudio(clock),
        mic: (_) => FakeMic(), stages: (_, _) => (
          recognizer: FakeRecognizer([]), translator: FakeTranslator(), voice: FakeVoice(),
          prices: const StagePrices(), setup: const {}, close: () {},
        ));
    await tester.pumpWidget(MaterialApp(home: SettingsView(controller: c, initialTab: 1)));
    final option = find.text('Detect multiple speakers by voice');
    await tester.ensureVisible(option);
    await tester.pumpAndSettle();
    await tester.tap(option);
    await tester.pumpAndSettle();
    expect(c.settingsStore.load().detectSpeakers, isFalse);
    final started = c.startLive();
    await wait(tester, .5);
    await started;
    expect(c.session!.speakerEmbedder, isNull);
    expect(c.otherSpeakerConsent, isFalse);
    final stopped = c.stop();
    await wait(tester, 4);
    await stopped;
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
  });

  test('voiced features separate different voices and distinguish a near harmonic duet', () async {
    expect(extractAcousticCue(Uint8List(32000)), isNull);
    final pulses = ByteData(32000);
    for (var i = 0; i < 16000; i++) {
      pulses.setInt16(2 * i, micPattern(i), Endian.little);
    }
    expect(extractAcousticCue(pulses.buffer.asUint8List()), isNull, reason: 'broadband impulses');
    final low = extractAcousticCue(_tone(120, harmonics: true))!;
    final again = (await const AcousticSpeakerEmbedder(useIsolate: false)
        .extract(_tone(120, phase: .8, harmonics: true)))!;
    final high = extractAcousticCue(_tone(240, harmonics: true))!;
    expect(low.embedding, hasLength(28));
    expect(low.voicedMs, inInclusiveRange(970, 1000));
    expect(low.snrDb, greaterThan(0));
    expect(_dot(low.embedding, low.embedding), closeTo(1, .0001));
    expect(_dot(low.embedding, again.embedding), greaterThan(.94));
    expect(_dot(low.embedding, high.embedding), lessThan(.65));
    for (final single in [low, high, again, extractAcousticCue(_tone(125))!]) {
      expect(single.overlapProb, lessThan(.25));
    }
    for (final complex in [false, true]) {
      expect(extractAcousticCue(_tone(125, second: 260, harmonics: complex))!.overlapProb,
          inInclusiveRange(.70, 1.0));
    }
  });

  test('two voices at 150 Hz with different formants keep their own labels across phase changes', () async {
    const embedder = AcousticSpeakerEmbedder(useIsolate: false);
    final tracker = SpeakerTracker();
    Future<String?> identify(bool bright, double phase) async {
      final data = ByteData(32000);
      for (var i = 0; i < 16000; i++) {
        final t = 2 * math.pi * 150 * i / 16000 + phase;
        final harmonics = bright
            ? .5 * math.sin(10 * t) + .7 * math.sin(15 * t) + .4 * math.sin(18 * t)
            : .7 * math.sin(2 * t) + .4 * math.sin(3 * t) + .2 * math.sin(4 * t);
        data.setInt16(2 * i, (8000 * (math.sin(t) + harmonics)).round(), Endian.little);
      }
      final cue = await embedder.extract(data.buffer.asUint8List());
      return tracker.assign(cue!)?.label;
    }

    for (final phase in [0.0, .6]) {
      expect(await identify(false, phase), 'Speaker A');
      expect(await identify(true, phase), 'Speaker B');
    }
    expect(tracker.speakerCount, 2);
  });

  test('the acoustic isolate returns a normalized cue for one second of voiced PCM', () async {
    final pcm = _tone(120, harmonics: true);
    final cue = (await const AcousticSpeakerEmbedder(useIsolate: true).extract(pcm))!;
    expect(cue.voicedMs, inInclusiveRange(970, 1000));
    expect(cue.snrDb, greaterThan(0));
    expect(cue.overlapProb, inInclusiveRange(0, .25));
    expect(cue.embedding, hasLength(28));
    expect(_dot(cue.embedding, cue.embedding), closeTo(1, .0001));
  });

  test('speaker duration thresholds, unreliable input, normalized matches and bounded labels', () {
    final t = SpeakerTracker();
    SpeakerAssignment? assign(List<double> v, int start, int ms, [double overlap = 0]) =>
        t.assign(_cue(v, ms: ms, overlap: overlap), startMs: start);
    expect(assign([1, 0], 0, 599), isNull);
    expect(assign([4, 0], 1000, 600)!.label, 'Speaker A');
    expect(assign([0, 1], 1600, 399), isNull);
    expect(assign([1, 0], 2000, 399), isNull);
    expect(assign([], 2400, 600), isNull);
    expect(assign([1, 0], 3000, 400)!.speakerId, 'spk_1');
    expect(assign([], 3499, 100, .65), isNull);
    expect(assign([0, 0], 6000, 1200), isNull);
    expect(assign([0, 1], 7100, 799), isNull);
    expect(assign([0, 1], 8100, 800)!.label, 'Speaker B');
    t.rename('spk_1', '  Emma  ');
    t.rename('spk_1', ' ');
    expect(assign([1, 0], 9000, 600)!.label, 'Emma');
    t.rename('spk_2', '名' * 33);
    expect(t.labelFor('spk_2'), '名' * 32);
  });

  test('a 0.68 match stays unknown until there is enough speech to establish a new voice', () {
    final t = SpeakerTracker();
    List<double> atSimilarity(double x) => [x, math.sqrt(1 - x * x)];
    final other = atSimilarity(.68);
    expect(t.assign(_cue([1, 0]))!.label, 'Speaker A');
    expect(t.assign(_cue(atSimilarity(.65), ms: 800)), isNull);
    expect(t.assign(_cue(other, ms: 1199)), isNull);
    expect(t.speakerCount, 1);
    expect(t.assign(_cue(atSimilarity(.78), ms: 400, overlap: .65))!.label, 'Speaker A');
    expect(t.assign(_cue([1, 0]))!.confidence, closeTo(1, .00001));
    expect(t.assign(_cue(other, ms: 1200))!.label, 'Speaker B');
  });

  test('overlap cannot seed or drag a centroid, partial matches stay unknown and IDs stop at H', () {
    final t = SpeakerTracker();
    SpeakerAssignment? assign(List<double> v, {int ms = 1200, double overlap = 0}) =>
        t.assign(_cue(v, ms: ms, overlap: overlap));
    List<double> unit(int i) => List<double>.generate(9, (j) => j == i ? 1 : 0);
    expect(assign(unit(1), overlap: .65)?.speakerId, isNull);
    expect(t.speakerCount, 0);
    expect(assign(unit(0))!.speakerId, 'spk_1');
    for (var i = 0; i < 30; i++) {
      final mixed = assign(unit(0)..[1] = .75, overlap: .65)!;
      expect((mixed.speakerId, mixed.label, mixed.overlap), ('spk_1', 'Speaker A', true));
      expect(mixed.confidence, closeTo(.8, .00001));
      expect(assign(unit(0)..[1] = 1, ms: 600), isNull);
    }
    expect(assign(unit(0))!.confidence, closeTo(1, .00001));
    for (var i = 1; i < 8; i++) {
      final next = assign(unit(i))!;
      expect([next.speakerId, next.label], ['spk_${i + 1}', 'Speaker ${String.fromCharCode(65 + i)}']);
    }
    expect(assign(unit(8)), isNull);
    expect(assign(unit(0)..[8] = 1), isNull);
  });

  test('late assignments split a Mandarin card with its suffix, even if labels arrive out of order', () {
    final updates = <(String, String)>[];
    final b = TurnBook(onRegroup: (s) => updates.add((s.id, s.turnId)))..samples = SampleClock(SystemClock());
    final a = _place(b, 0), next = _place(b, 1), last = _place(b, 2);
    expect(b.turns, hasLength(1));
    b.assignSpeaker(a, 'spk_1', 'Speaker A');
    expect(b.assignSpeaker(next, 'spk_2', 'Speaker B', overlap: true), isTrue);
    expect(updates, [('s2', 't2'), ('s3', 't2')]);
    expect(b.turns.map((t) => t.endSample), [14000, 46000]);
    expect(b.turns.last.hasOverlap, isTrue);
    expect(last.turnId, next.turnId);
    final later = _place(b, 3, speaker: 'spk_1');
    expect(later.turnId, 't3');
    b.assignSpeaker(last, 'spk_1', 'Speaker A');
    expect(b.totalTurns, 4);
    expect(b.turns.map((t) => t.id), ['t1', 't2', 't4', 't3']);
    final other = TurnBook()..samples = SampleClock(SystemClock());
    final first = _place(other, 0), second = _place(other, 1);
    other.assignSpeaker(second, 'spk_2', 'B');
    other.assignSpeaker(first, 'spk_1', 'A');
    expect(other.turns.map((t) => t.speakerLabel), ['A', 'B']);
  });

  test('a late unknown splits both known neighbors and regrouping cannot join them again', () {
    final moved = <(String, String)>[];
    final b = TurnBook(onRegroup: (s) => moved.add((s.id, s.turnId)))..samples = SampleClock(SystemClock());
    final first = _place(b, 0), middle = _place(b, 1), last = _place(b, 2);
    b.assignSpeaker(first, 'spk_1', 'A');
    b.assignSpeaker(last, 'spk_1', 'A');
    expect(b.markSpeakerUnknown(middle), isTrue);
    expect(moved, [('s2', 't2'), ('s3', 't3')]);
    expect(b.turns.map((t) => (t.speakerId, t.endSample)), [('spk_1', 14000), (null, 30000), ('spk_1', 46000)]);
    final unknown = _place(b, 3);
    b.markSpeakerUnknown(unknown);
    final known = _place(b, 4, speaker: 'spk_1');
    expect(known.turnId, isNot(unknown.turnId));
  });

  Session start(FakeAsync a, _Cues cues, MemoryJournal log) {
    final clock = FakeClock(a);
    final s = Session(clock: clock, mic: FakeMic(), recognizer: FakeRecognizer([]), translator: FakeTranslator(),
        voice: FakeVoice(), journal: log, sink: MixerSink(backend: FakeAudio(clock))..open(), speakerEmbedder: cues);
    unawaited(s.start());
    a.flushMicrotasks();
    s.ring.add(MicFrame(Uint8List(32000 * 8), 0));
    return s;
  }

  void hear(Session s, int i, String text) =>
      s.link.onFinal(FinalSentence(text, label: i == 0 ? 'en' : 'zh',
          startSample: i * 16000, endSample: (i + 1) * 16000));

  test('a 300 ms 好的 just after English never inherits Speaker A in Live, History or Markdown', () {
    fakeAsync((a) {
      final log = MemoryJournal(), cues = _Cues()..cues.addAll([_cue([1, 0], ms: 1000), _cue([0, 1], ms: 300)]);
      final s = start(a, cues, log);
      hear(s, 0, 'Shall we go?');
      a.flushMicrotasks();
      expect(s.book.turns.single.speakerLabel, 'Speaker A');
      // The partner starts 200 ms after the English sentence ends.
      s.link.onFinal(FinalSentence('好的', label: 'zh', startSample: 19200, endSample: 24000));
      a.flushMicrotasks();
      expect(cues.requests, [32000, 9600]);
      final reply = s.book.turns.last;
      expect((reply.lang, reply.heard, reply.speakerId, reply.speakerLabel), (Lang.zh, '好的', null, null));
      expect(reply.sentences.single.speakerId, isNull);
      unawaited(s.stop());
      a.elapse(const Duration(seconds: 5));
      expect(log.finished, isTrue);
      final record = log.record;
      expect(record.sentences.first['speaker_id'], 'spk_1');
      final saved = record.sentences.last;
      expect(saved['heard_text'], '好的');
      expect(log.rows.where((r) => r['id'] == saved['id'] &&
          (r.containsKey('speaker_id') || r.containsKey('speaker_label'))), isEmpty);
      expect(sentenceSearchText(saved), isNot(contains('spk_1')));
      final markdown = renderMarkdown(record);
      expect(markdown, contains('| Speaker A (EN) | Shall we go? |'));
      expect(markdown, contains('| Speaker 2 (ZH) | 好的 |'));
      expect(markdown, isNot(contains('Speaker A (ZH)')));
    });
  });

  for (final (ms, reverse) in [(300, false), (700, false), (300, true)]) {
    test('unknown English OK has its own card at ${ms}ms, reply first $reverse', () => fakeAsync((a) {
      final log = MemoryJournal(), cues = _Cues();
      final known = _cue([1, 0], ms: 2000), unknown = _cue([0, 1], ms: ms == 700 ? 250 : ms);
      cues.cues.addAll(reverse ? [unknown, known] : [known, unknown]);
      final s = start(a, cues, log);
      const question = 'Are we ready to go?';
      final firstEnd = reverse ? ms * 16 : 32000;
      s.link.onFinal(FinalSentence(reverse ? 'OK' : question, label: 'en', startSample: 0, endSample: firstEnd));
      a.flushMicrotasks();
      expect(s.book.turns.single.speakerLabel, reverse ? null : 'Speaker A');
      final next = firstEnd + 3200;
      s.link.onFinal(FinalSentence(reverse ? question : 'OK', label: 'en', startSample: next,
          endSample: next + (reverse ? 32000 : ms * 16)));
      if (!reverse && ms < 400) {
        expect(s.book.turns.last.heard, 'OK', reason: 'isolated even before extraction completes');
        expect(s.book.turns.last.speakerLabel, isNull);
      }
      a.flushMicrotasks();
      final turns = s.book.turns;
      expect(cues.requests, reverse ? [ms * 32, 64000] : [64000, ms * 32]);
      expect(turns, hasLength(2));
      final reply = turns[reverse ? 0 : 1], speaker = turns[reverse ? 1 : 0];
      expect((reply.heard, reply.speakerId, reply.speakerLabel), ('OK', null, null));
      expect(reply.sentences.single.speakerChecked, isTrue);
      expect((speaker.heard, speaker.speakerLabel), (question, 'Speaker A'));
      unawaited(s.stop());
      a.elapse(const Duration(seconds: 5));
      final record = log.record, markdown = renderMarkdown(record);
      expect(record.end!['turns'], 2);
      expect(record.sentences.map((r) => r['turn_id']), turns.map((t) => t.id));
      expect(record.sentences.singleWhere((r) => r['heard_text'] == 'OK')['speaker_id'], isNull);
      expect(markdown, contains('Sentences: 2 in 2 cards'));
      final rows = markdown.split('\n');
      expect(rows.singleWhere((r) => r.startsWith('| ${reply.id} |')), contains('| Speaker 1 (EN) | OK |'));
      expect(rows.singleWhere((r) => r.startsWith('| ${speaker.id} |')), contains('| Speaker A (EN) | $question |'));
    }));
  }

  test('Stop isolates a pending reply before session_end without waiting for speaker detection', () => fakeAsync((a) {
    final log = MemoryJournal(), cues = _Cues()..cues.add(_cue([1, 0]));
    final s = start(a, cues, log);
    hear(s, 0, 'Hello.');
    s.link.onFinal(const FinalSentence('OK', startSample: 16000, endSample: 27200));
    a.elapse(const Duration(seconds: 1));
    expect(cues.requests, [32000, 22400]);
    final reply = s.book.turns.single.sentences.last;
    expect(reply.speakerChecked, isFalse);
    var stopped = false;
    unawaited(s.stop().then((_) { stopped = true; }));
    a.elapse(Duration.zero);
    expect(stopped, isTrue);
    expect(reply.speakerChecked, isTrue);
    expect(s.book.turns.map((t) => t.speakerLabel), ['Speaker A', null]);
    expect(log.finished, isTrue);
    expect(log.rows.last['type'], 'session_end');
    expect(log.record.end!['turns'], 2);
    expect(log.record.sentences.last['turn_id'], 't2');
    cues.pending.complete(_cue([0, 1]));
    a.flushMicrotasks();
    expect(reply.speakerId, isNull);
    expect(s.speakers.speakerCount, 1);
  }));

  test('failed extraction and missing PCM isolate unknown speech from a named voice', () => fakeAsync((a) {
    final log = MemoryJournal(), cues = _Cues()..cues.add(_cue([1, 0]));
    final s = start(a, cues, log);
    hear(s, 6, '行吗？');
    hear(s, 7, '好。');
    a.flushMicrotasks();
    cues.pending.completeError(StateError('unavailable'));
    a.flushMicrotasks();
    hear(s, 8, '可以。'); // Beyond the eight seconds in the ring.
    expect(cues.requests, hasLength(2));
    expect(s.book.turns.map((t) => t.speakerLabel), ['Speaker A', null]);
    expect(s.book.turns.last.sentences.map((x) => x.speakerChecked), [true, true]);
    unawaited(s.stop());
    a.elapse(const Duration(seconds: 5));
  }));

  test('mixed voices get an unlabelled Mandarin card without creating Speaker C', () {
    fakeAsync((a) {
      final log = MemoryJournal(), cues = _Cues()..cues.addAll([_cue([1, 0], ms: 1000), _cue([0, 1], ms: 1000)]);
      final s = start(a, cues, log);
      hear(s, 0, 'Good morning.');
      hear(s, 1, '早上好。');
      s.link.onFinal(FinalSentence('一起说。', label: 'zh', startSample: 32000, endSample: 51200));
      a.flushMicrotasks();
      expect(s.book.turns.map((t) => t.speakerLabel), ['Speaker A', 'Speaker B']);
      final mixed = s.book.turns.last.sentences.last;
      var notified = false;
      s.onChange = () => notified = mixed.overlapFlag && log.rows.last['overlap'] == true;
      cues.pending.complete(_cue([1, 1], overlap: .65));
      a.flushMicrotasks();
      expect(notified, isTrue);
      expect(s.speakers.speakerCount, 2);
      expect(s.book.turns.map((t) => t.speakerLabel), ['Speaker A', 'Speaker B', null]);
      expect(log.record.sentences.last['turn_id'], s.book.turns.last.id);
      expect(s.book.turns.last.hasOverlap, isTrue);
      expect((mixed.speakerId, mixed.speakerLabel, mixed.overlapFlag), (null, null, true));
      expect(log.rows.where((r) => r['overlap'] == true).single,
          {'type': 'sentence_update', 'id': mixed.id, 'overlap': true});
      expect(log.record.sentences.last['overlap'], isTrue);
      expect(renderMarkdown(log.record), allOf(contains('2+ voices'), isNot(contains('Speaker C'))));
      expect(s.speakers.assign(_cue([1, 0], ms: 400))!.confidence, closeTo(1, .00001));
      expect(s.speakers.assign(_cue([0, 1], ms: 400))!.confidence, closeTo(1, .00001));
      unawaited(s.stop());
      a.elapse(const Duration(seconds: 5));
    });
  });

  test('one bilingual voice, another Mandarin speaker, regroup, rename, fold, export and privacy', () {
    fakeAsync((a) {
      final log = MemoryJournal(), cues = _Cues()..cues.addAll([
        _cue([1, 0]), _cue([1, 0], overlap: .85), _cue([0, 1]),
      ]);
      final s = start(a, cues, log);
      Set<Lang> policy(Lang _) => const {Lang.en};
      s.playback.voiceConsents = policy;
      hear(s, 0, 'Good morning.');
      hear(s, 1, '谢谢你。');
      hear(s, 2, '没问题。');
      a.elapse(Duration.zero);
      expect(cues.requests, [32000, 32000, 32000]);
      expect(s.book.turns.map((t) => t.speakerId), ['spk_1', 'spk_1', 'spk_2']);
      s.renameSpeaker('spk_1', '  Morgan  ');
      expect(s.book.turns.map((t) => t.speakerLabel), ['Morgan', 'Morgan', 'Speaker B']);
      expect(s.book.turns.expand((t) => t.sentences).every((x) => x.voiceConsents == null), isTrue);
      expect(s.playback.voiceConsents, same(policy));
      expect(log.rows.where((r) => r['type'] == 'speaker_rename').single['speaker_label'], 'Morgan');
      expect(log.record.sentences.map((r) => r['speaker_label']), ['Morgan', 'Morgan', 'Speaker B']);
      expect(log.record.sentences.map((r) => r['turn_id']), s.book.turns.map((t) => t.id));
      expect(renderMarkdown(log.record),
          allOf(contains('Morgan (EN)'), contains('Morgan (ZH)'), contains('2+ voices')));
      expect(jsonEncode(log.rows), isNot(contains('embedding')));
      unawaited(s.stop());
      a.elapse(const Duration(seconds: 5));
      expect(log.record.end!['turns'], 3);
    });
  });

  test('a stalled embedder accepts at most four clips and cannot update a stopped journal', () => fakeAsync((a) {
    final log = MemoryJournal(), cues = _Cues();
    final s = start(a, cues, log);
    for (var i = 0; i < 7; i++) {
      hear(s, i, i == 0 ? 'Hello.' : '你好。');
    }
    a.elapse(Duration.zero);
    expect(s.book.totalSentences, 7);
    expect(s.book.turns.expand((t) => t.sentences).skip(4).every((x) => x.speakerChecked), isTrue);
    expect(cues.requests.length, inInclusiveRange(1, 4));
    a.elapse(const Duration(seconds: 1)); // Let translations finish before timing the stalled speaker job.
    unawaited(s.stop());
    a.elapse(Duration.zero);
    expect(log.finished, isTrue);
    expect(s.book.turns.expand((t) => t.sentences).every((x) => x.speakerChecked), isTrue);
    final count = log.rows.length;
    cues.pending.complete(_cue([1, 0]));
    a.flushMicrotasks();
    expect(cues.requests, hasLength(1));
    expect(log.rows.length, count);
    expect(log.record.sentences.every((r) => !r.containsKey('speaker_id')), isTrue);
  }));

  test('exactly four finals fit behind a delayed extraction and the next batch can run', () => fakeAsync((a) {
    final log = MemoryJournal(), cues = _Cues();
    final s = start(a, cues, log);
    for (var i = 0; i < 6; i++) {
      hear(s, i, i == 0 ? 'Morning.' : '下午好。');
    }
    a.flushMicrotasks();
    cues.pending.complete(_cue([1, 0]));
    a.flushMicrotasks();
    expect(cues.requests, hasLength(4));
    expect(log.record.sentences.where((r) => r['speaker_id'] != null), hasLength(4));
    hear(s, 6, '可以。');
    a.flushMicrotasks();
    expect(cues.requests, hasLength(5));
    unawaited(s.stop());
    a.elapse(const Duration(seconds: 5));
    expect(log.finished, isTrue);
  }));

  test('legacy labels and notes remain unchanged and malformed renames cannot relabel unknown voices', () {
    final legacy = CallRecord.fold('session_legacy', [
      '{"type":"sentence","id":"s","speaker":2,"turn_id":"t1","heard_text":"你好"}',
      '{"type":"speaker_rename","speaker_label":"Stray"}',
    ]);
    expect(legacy.sentences.single.containsKey('speaker_label'), isFalse);
    expect(renderMarkdown(legacy), contains('| t1 |  | Speaker 2 (ZH) | 你好 |  | unfinished |  |  |'));
  });

  test('speaker guard transitions record the corresponding sample boundaries', () => fakeAsync((a) {
    final h = Harness(a, []);
    h.start();
    h.session.setAudioMode(AudioRoutingMode.speakerEchoGuard);
    h.run(.2);
    h.session.playback..open('probe', Lang.en)..add('probe', Uint8List(4800))..end('probe');
    expect(h.session.isMicPausedBySpeaker, isTrue);
    h.run(.2);
    h.session.setAudioMode(AudioRoutingMode.headsetFullDuplex);
    expect(h.memory.traces('speaker_guard').map((r) => (r['muted'], r['sample'])), [(true, 3200), (false, 6400)]);
    h.stop();
    h.drain();
  }));

  for (final (query, transcript) in [('钱', '多少钱？'), ('돈', '돈이요')]) {
    testWidgets('History searches transcripts on the first single-character query "$query"', (tester) async {
      _saved(dir, heard: transcript);
      final c = AppController(paths: paths, windows: true, ops: FileOps(pause: (_) {}));
      addTearDown(c.dispose);
      await tester.pumpWidget(MaterialApp(home: HistoryView(controller: c)));
      await tester.pumpAndSettle();
      final search = find.byKey(const ValueKey('history-search'));
      expect(find.text('Station'), findsOneWidget);
      await tester.enterText(search, query);
      await tester.pumpAndSettle();
      expect(find.text('Station'), findsOneWidget);
      await tester.enterText(search, 'v'); // Only in the translation, "Invoice".
      await tester.pumpAndSettle();
      expect(find.text('No matching calls.'), findsOneWidget);
    });
  }

  testWidgets('History during a call is searchable and read-only, including the detail page and back navigation',
      (tester) async {
    final clock = TesterClock(tester), audio = FakeAudio(clock);
    final saved = _saved(dir);
    final c = AppController(paths: paths, clock: clock, backend: audio, ops: FileOps(pause: (_) {}), windows: true,
        mic: (_) => FakeMic(), stages: (_, _) => (
          recognizer: FakeRecognizer([]), translator: FakeTranslator(), voice: FakeVoice(),
          prices: const StagePrices(), setup: const {}, close: () {},
        ));
    final record = c.loadCall(saved.callId)!;
    final replay = c.heardReplay(record, record.sentences.first)!;
    c.saveKey('fake-widget');
    await tester.pumpWidget(LiveTranslatorApp(controller: c));
    await tester.tap(find.byKey(const ValueKey('start-stop')));
    await wait(tester, .6);
    final session = c.session!;
    expect(c.running && c.mixer.isOpen, isTrue);
    expect(session.speakerEmbedder, isA<AcousticSpeakerEmbedder>());
    expect(c.listCalls().map((s) => s.id), [saved.callId]);
    expect(c.loadCall(session.journal.callId), isNull);
    final closes = audio.closes;
    const blocked = 'Stop the live call before replaying or deleting.';
    void denied() {
      c.stopReplay();
      expect([c.replay('missing', Lang.en), replay(), c.heardReplay(record, record.sentences.first)!()],
          [blocked, blocked, blocked]);
      expect(() => c.deleteCall(saved.callId), throwsA(isA<StateError>().having((e) => e.message, 'reason', blocked)));
      expect(() => c.exportCall(saved.callId), throwsStateError);
      expect(saved.file.existsSync(), isTrue);
      expect(audio.closes, closes);
    }
    denied();
    final a = _place(session.book, 0, lang: Lang.en), b = _place(session.book, 1);
    session.book.assignSpeaker(a, 'spk_1', 'Speaker A', overlap: true);
    session.book.assignSpeaker(b, 'spk_1', 'Speaker A');
    for (final mode in [TranscriptViewMode.speakers, TranscriptViewMode.faceToFace, TranscriptViewMode.bubbles]) {
      c.setTranscriptViewMode(mode);
      c.setDirectionFilter(DirectionFilter.you);
      await tester.pump();
      expect(find.byTooltip('Translation paused · audio still recorded'), findsOneWidget);
      expect(find.text('Speaker A'), findsNWidgets(2));
      expect(find.text('2+ voices'), findsOneWidget);
    }
    c.setDirectionFilter(DirectionFilter.both);
    await tester.pump();
    await tester.tap(find.text('Speaker A').first);
    await wait(tester, .5);
    expect(find.text('Rename speaker'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Mei');
    await tester.tap(find.text('Save'));
    await wait(tester, .5);
    expect(find.text('Mei'), findsNWidgets(2));
    expect([c.otherSpeakerConsent, c.voicePolicy.shouldClone(Lang.zh), a.voiceConsents], [false, false, null]);
    c.setOtherSpeakerConsent(true);
    c.setOtherSpeakerConsent(true);
    c.setOtherSpeakerConsent(false);
    await tester.tap(find.byTooltip('History (read-only during call)'));
    await wait(tester, .6);
    const banner = 'Live call active — History is read-only';
    expect(find.text(banner), findsOneWidget);
    expect(find.byType(ListTile), findsOneWidget);
    for (final query in ['no match', '发', 'lin', 'INVOICE', '发票', 'spk_2', 'zh', 'offline', '2026-12', 'station']) {
      await tester.enterText(find.byKey(const ValueKey('history-search')), query);
      await tester.pump();
      expect(find.text('Station'), query == 'no match' ? findsNothing : findsOneWidget, reason: query);
    }
    await tester.tap(find.text('Station'));
    await wait(tester, .6);
    expect(find.text(banner), findsOneWidget);
    for (final stat in ['1:02', '2 sentences', '2 turns', '1 speaker', '1 figure warning', '1 reconnect', '¥0.37']) {
      expect(find.textContaining(stat), findsOneWidget, reason: stat);
    }
    for (final tip in ['Delete call', 'Export Markdown']) {
      final icon = find.ancestor(of: find.byTooltip(tip), matching: find.byType(IconButton));
      expect(tester.widget<IconButton>(icon).onPressed, isNull);
    }
    for (final label in ['Heard', 'Voice']) {
      expect(tester.widget<TextButton>(find.widgetWithText(TextButton, label)).onPressed, isNull);
    }
    await tester.enterText(find.byKey(const ValueKey('call-search')), 'lin');
    await tester.pump();
    expect(find.text('Station'), findsNothing);
    expect(find.text('Lin'), findsOneWidget);
    expect(find.text('2+ voices'), findsOneWidget);
    await tester.pageBack();
    await wait(tester, .6);
    await tester.pageBack();
    await wait(tester, .6);
    expect((c.running, c.mixer.isOpen, audio.closes), (true, true, closes));
    session.status = SessionStatus.stopping;
    denied();
    session.status = SessionStatus.running;
    final stopped = c.stop();
    await wait(tester, 5);
    await stopped;
    final log = c.loadCall(session.journal.callId)!;
    expect(log.traces.where((r) => r['event'] == 'consent').map((r) => r['other_speaker_consent']), [true, false]);
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
  });
}
