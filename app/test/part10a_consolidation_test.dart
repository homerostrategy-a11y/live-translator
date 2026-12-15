import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/config/keys.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/turns.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import 'package:live_translator_2/providers/alibaba/qwen_live_set.dart';
import 'package:live_translator_2/providers/google/gemini_live_set.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/store/journal.dart';
import 'package:live_translator_2/store/retention.dart';
import 'package:live_translator_2/ui/app.dart';
import 'package:live_translator_2/ui/controller.dart';

import 'fakes/fake_wire.dart';
import 'fakes/harness.dart';
import 'part1_ui_skins_test.dart' show controllerFor, display, keyed, press;

Directory _fixture() {
  final dir = Directory.systemTemp.createTempSync('lt2_10a_fixture_');
  addTearDown(() => dir.deleteSync(recursive: true));
  return dir;
}

class _Mic implements MicSource {
  late StreamController<Uint8List> input;
  @override
  Future<Stream<Uint8List>> start() async {
    input = StreamController<Uint8List>();
    return input.stream;
  }
  @override
  Future<void> stop() async { unawaited(input.close()); }
}

class _FullDisk extends FileOps {
  @override
  WavWriter recording(File file, int rate) => _FullWav(file, rate);
}

class _FullWav extends WavWriter {
  _FullWav(super.file, super.sampleRate);
  @override
  void add(Uint8List pcm16) => throw const FileSystemException('Fixture disk full');
}

class _PartialDisk extends FileOps {
  _PartialDisk() : super(pause: (_) {});
  bool blocked = true;
  int? cut;
  @override
  void appendBytes(File file, int offset, List<int> bytes, {bool flush = true}) {
    if (blocked) throw const FileSystemException('Fixture busy');
    final length = cut;
    if (length != null) {
      cut = null;
      super.appendBytes(file, offset, bytes.sublist(0, length), flush: flush);
      throw const FileSystemException('Fixture short write');
    }
    super.appendBytes(file, offset, bytes, flush: flush);
  }
}

void main() {
  test('new and legacy settings select Qwen and Instant, and forget the old chain models', () {
    expect(EngineChoice.values.map((e) => e.id), ['qwen_live', 'gemini4_live', 'openrouter_text', 'offline_demo']);
    for (final settings in [const AppSettings(), AppSettings.fromJson({}), AppSettings.fromJson({
      'engine': 'alibaba_chain', 'recognizer': 3, 'translator': [], 'voice': 'Ethan',
    })]) {
      expect(settings.engine.title, 'Qwen 3.8 LiveTranslate');
      expect(settings.smoothnessMode.buttonLabel, 'Instant');
      expect(settings.toJson().keys, isNot(contains(anyOf('recognizer', 'translator', 'voice'))));
    }
    for (final id in ['demo', 'mock', 'offline_demo']) {
      expect(EngineChoiceMeta.fromId(id), EngineChoice.offlineDemo);
    }
    expect(() => liveStages(const Keys(), const AppSettings(engine: EngineChoice.offlineDemo)), throwsStateError);
  });

  testWidgets('a missing key opens Keys directly and the selected demo has one honest Start/Stop', (t) async {
    display(t);
    final c = controllerFor(t);
    await t.pumpWidget(LiveTranslatorApp(controller: c));
    expect(c.directionFilter, DirectionFilter.both);
    for (final (engine, provider) in [(EngineChoice.qwenLive, 'Alibaba Model Studio'),
        (EngineChoice.gemini4Live, 'Google AI Studio'), (EngineChoice.openrouterText, 'OpenRouter')]) {
      c.setEngine(engine);
      await t.pump();
      await press(t, keyed('start-stop'));
      expect(c.session, isNull);
      expect(c.error, contains(provider));
      await press(t, find.text('Open Keys'));
      expect(find.byType(TabBarView), findsOneWidget);
      final tabs = DefaultTabController.of(t.element(find.byType(TabBarView)));
      expect(tabs.index, 3);
      Navigator.pop(t.element(find.byType(TabBarView)));
      await t.pumpAndSettle();
    }
    c.setEngine(EngineChoice.offlineDemo);
    await t.pump();
    expect(find.text('Start Offline Demo'), findsOneWidget);
    expect(keyed('demo'), findsNothing);
    await press(t, keyed('start-stop'));
    expect(find.text('Stop Offline Demo'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle(const Duration(milliseconds: 50));
    expect(find.text('Offline Demo Active'), findsOneWidget);
    await press(t, find.text('Keep Translating'));
    await press(t, keyed('start-stop'));
    await t.pump(const Duration(seconds: 3));
    await t.pumpWidget(const SizedBox());
    c.dispose();
  });

  test('speaker sentences alternate after 220 ms, same lane continues and headset plays both', () {
    fakeAsync((a) {
      final h = Harness(a, []), q = h.session.playback;
      q.setSpeakerMode(true);
      void add(String id, Lang lane) => q..open(id, lane)..add(id, Uint8List(4800))..end(id);
      add('a', Lang.en);
      add('b', Lang.en);
      add('c', Lang.zh);
      add('d', Lang.zh);
      expect(h.audio.pushedMs, [0, 100]);
      void tick(int ms) => a.elapse(Duration(milliseconds: ms));
      tick(319);
      expect(h.audio.pushedMs, [0, 100]);
      tick(1);
      expect(h.audio.pushedMs, [100, 100]);
      tick(320);
      expect(h.audio.pushedMs, [100, 200]);
      tick(320);
      expect(h.audio.pushedMs, [200, 200]);
      add('e', Lang.zh);
      tick(100);
      expect(h.audio.pushedMs, [300, 200]);
      add('f', Lang.en);
      q.setSpeakerMode(false);
      expect(h.audio.queuedMs(0), 100);
      expect(h.audio.queuedMs(1), 100);
      q.clear();
      tick(1000);
      expect(a.pendingTimers, isEmpty);
    });
  });

  test('switching to the loudspeaker preserves only the inaudible lane’s unplayed headset samples', () {
    fakeAsync((a) {
      final h = Harness(a, []), q = h.session.playback;
      q..open('en', Lang.en)..add('en', Uint8List(4800))..open('zh', Lang.zh)..add('zh', Uint8List(14400))..end('zh');
      a.elapse(const Duration(milliseconds: 150)); // EN is waiting for a second packet. ZH is still sounding.
      q.setSpeakerMode(true);
      expect([h.audio.queuedMs(0), h.audio.queuedMs(1)], [150, 0]);
      q..add('en', Uint8List(4800))..end('en');
      a.elapse(const Duration(milliseconds: 369));
      expect(h.audio.queuedMs(1), 0);
      a.elapse(const Duration(milliseconds: 1));
      expect(h.audio.queuedMs(1), 100);
      q.clear();
    });
  });

  test('two sounding headset lanes switch to mono without losing or replaying their played prefix', () {
    fakeAsync((a) {
      final h = Harness(a, []), q = h.session.playback;
      q..open('en', Lang.en)..add('en', Uint8List(9600))..end('en')
          ..open('zh', Lang.zh)..add('zh', Uint8List(9600))..end('zh');
      a.elapse(const Duration(milliseconds: 50));
      q.setSpeakerMode(true);
      expect([h.audio.queuedMs(0), h.audio.queuedMs(1)], [0, 150]);
      a.elapse(const Duration(milliseconds: 369));
      expect(h.audio.queuedMs(0), 0);
      a.elapse(const Duration(milliseconds: 1));
      expect([h.audio.queuedMs(0), h.audio.queuedMs(1)], [150, 0]);
      q.clear();
    });
  });

  test('a Gemini goAway drains the old voice and sends fresh mic frames to its replacement', () {
    fakeAsync((a) {
      final wire = FakeSockets()..onOpen = (s) => s.serve({'setupComplete': {}});
      final set = GeminiLiveSet(const Keys(geminiApiKey: 'fixture'), open: wire.open);
      final events = <RecognizerEvent>[];
      late RecognizerConnection conn;
      unawaited(set.connect(firstSample: 0).then((c) { conn = c; c.events.listen(events.add); }));
      a.flushMicrotasks();
      final old = wire.opened.firstWhere((s) {
        final config = (s.sentJson.first['setup'] as Map<String, Object?>)['generationConfig'] as Map<String, Object?>;
        return (config['translationConfig'] as Map<String, Object?>)['targetLanguageCode'] == 'zh-Hans';
      });
      conn.send(MicFrame(Uint8List(3200), 0));
      old.serve({'serverContent': {'inputTranscription': {'text': 'Hello', 'finished': true}}});
      a.flushMicrotasks();
      final text = <TranslationUpdate>[], pcm = <Uint8List>[];
      final turn = events.whereType<LiveFinal>().single.turn!;
      turn.text.listen(text.add);
      turn.audio.listen(pcm.add);
      old.serve({'goAway': {'timeLeft': '6s'}});
      a.flushMicrotasks();
      expect(wire.opened, hasLength(3));
      final prior = old.sentJson.length, fresh = wire.opened.last;
      conn.send(MicFrame(Uint8List(3200), 1600));
      expect(old.sentJson, hasLength(prior));
      expect(jsonEncode(fresh.sentJson.last), contains(base64Encode(Uint8List(3200))));
      old.serve({'serverContent': {'outputTranscription': {'text': '你好'},
        'modelTurn': {'parts': [{'inlineData': {'data': 'AQI='}}]}, 'turnComplete': true}});
      a.flushMicrotasks();
      expect(text.last.text, '你好');
      expect(pcm.single, [1, 2]);
      expect(events.whereType<ConnectionClosed>(), isEmpty);
      a.elapse(const Duration(seconds: 6));
      expect(old.closed, isTrue);
      expect(fresh.closed, isFalse);
      unawaited(set.close());
      a.flushMicrotasks();
    });
  });

  test('a stalled Gemini drain closes at six seconds in use and at the shorter Stop deadline', () {
    fakeAsync((a) {
      final wire = FakeSockets()..onOpen = (s) => s.serve({'setupComplete': {}});
      final set = GeminiLiveSet(const Keys(geminiApiKey: 'fixture'), open: wire.open);
      final clock = FakeClock(a), mic = _Mic(), h = Harness(a, []);
      final s = Session(clock: clock, mic: mic, recognizer: set, translator: set.translator,
          voice: set.voice, sink: h.sink, journal: MemoryJournal());
      unawaited(s.start());
      a.flushMicrotasks();
      void leaveReplyPending(FakeSocket socket, String words) {
        mic.input.add(Uint8List(3200)..fillRange(0, 3200, 25));
        a.flushMicrotasks();
        socket.serve({'serverContent': {'inputTranscription': {'text': words, 'finished': true}}});
        a.flushMicrotasks();
      }

      final old = wire.opened.first;
      leaveReplyPending(old, 'First phrase');
      old.serve({'goAway': {}});
      a.elapse(const Duration(milliseconds: 5999));
      expect(old.closed, isFalse);
      a.elapse(const Duration(milliseconds: 1));
      expect(old.closed, isTrue);
      final retiring = wire.opened.last;
      leaveReplyPending(retiring, 'Second phrase');
      retiring.serve({'goAway': {}});
      a.flushMicrotasks();
      expect(retiring.closed, isFalse);
      final fresh = wire.opened.last;
      unawaited(s.stop());
      expect(retiring.closed, isFalse);
      fresh.serve({'goAway': {}});
      a.elapse(const Duration(milliseconds: 1499));
      expect(retiring.closed, isFalse);
      a.elapse(const Duration(milliseconds: 1));
      expect(retiring.closed, isTrue);
      expect(wire.opened, hasLength(4));
      expect(s.reconnects, 0);
      unawaited(set.close());
    });
  });

  test('a Gemini replacement can finalize first without taking the retiring socket’s microphone span', () {
    fakeAsync((a) {
      final wire = FakeSockets()..onOpen = (s) => s.serve({'setupComplete': {}});
      final set = GeminiLiveSet(const Keys(geminiApiKey: 'fixture'), open: wire.open);
      final finals = <FinalSentence>[];
      late RecognizerConnection pair;
      unawaited(set.connect(firstSample: 0).then((c) {
        pair = c;
        c.events.listen((e) { if (e is FinalSentence) finals.add(e); });
      }));
      a.flushMicrotasks();
      final old = wire.opened.first;
      void speech(int start) => pair.send(MicFrame(Uint8List(3200)..fillRange(0, 3200, 25), start));
      void heard(FakeSocket socket, String words) => socket.serve({'serverContent': {
        'inputTranscription': {'text': words, 'finished': true}, 'turnComplete': true,
      }});
      speech(0);
      old.serve({'goAway': {}});
      a.flushMicrotasks();
      speech(1600);
      heard(wire.opened.last, 'Second phrase');
      heard(old, 'First phrase');
      a.flushMicrotasks();
      expect(finals.map((f) => (f.text, f.startSample, f.endSample)),
          [('Second phrase', 1600, 3200), ('First phrase', 0, 1600)]);
      unawaited(set.close());
      a.flushMicrotasks();
    });
  });

  test('grant preserves a pending Qwen reply, fences mic input and revocation aborts the drain', () {
    fakeAsync((a) {
      var ack = true;
      final wire = FakeSockets()..onOpen = (s) {
        s.onJson = (_, m) {
          if (m['type'] == 'session.update' && ack) s.serve({'type': 'session.updated'});
          if (m['type'] == 'session.finish') s.serve({'type': 'session.finished'});
        };
        s.serve({'type': 'session.created'});
      };
      final set = QwenLiveSet(const AlibabaEndpoint('fixture'), open: wire.open, directionFilter: DirectionFilter.them);
      final clock = FakeClock(a), mic = _Mic(), journal = MemoryJournal();
      final h = Harness(a, []);
      final session = Session(clock: clock, mic: mic, recognizer: set, translator: set.translator, voice: set.voice,
          sink: h.sink, journal: journal, prices: set.prices, speedups: set.speedups, deadlines: set.deadlines,
          directionFilter: DirectionFilter.them);
      unawaited(session.start());
      a.flushMicrotasks();
      final old = wire.opened.last;
      mic.input.add(Uint8List(3200));
      a.flushMicrotasks();
      old.serve({'type': 'input_audio_buffer.speech_started', 'item_id': 'one', 'audio_start_ms': 0});
      old.serve({'type': 'conversation.item.input_audio_transcription.delta', 'item_id': 'one', 'delta': '你好'});
      a.flushMicrotasks();
      ack = false;
      set.updateVoicePolicy(const VoicePolicy(otherSpeakerConsent: true), DirectionFilter.them);
      a.flushMicrotasks();
      expect(wire.opened, hasLength(2));
      final replacement = wire.opened.last, committed = old.audioBytes;
      mic.input.add(Uint8List(1280));
      a.flushMicrotasks();
      expect([old.audioBytes, replacement.audioBytes], [committed, 0]);
      replacement.serve({'type': 'session.updated'});
      old.serve({'type': 'conversation.item.input_audio_transcription.completed',
          'item_id': 'one', 'transcript': '你好'});
      old.serve({'type': 'response.text.done', 'item_id': 'one', 'text': 'Hello'});
      old.serve({'type': 'response.audio.delta', 'item_id': 'one', 'delta': base64Encode(Uint8List(4800))});
      old.serve({'type': 'response.done', 'item_id': 'one', 'response': {'status': 'completed'}});
      a.elapse(const Duration(milliseconds: 300));
      expect(replacement.audioBytes, 1280);
      final card = session.book.turns.single.sentences.single;
      expect((card.translation, card.state, card.translationBroken), ('Hello', SentenceState.played, false));
      expect(session.reconnects, 0);
      ack = true;
      set.updateVoicePolicy(const VoicePolicy(cloneFrequency: 'always', otherSpeakerConsent: true),
          DirectionFilter.them);
      a.flushMicrotasks();
      expect(replacement.closed, isFalse);
      set.updateVoicePolicy(const VoicePolicy(), DirectionFilter.them);
      expect(replacement.closed, isTrue);
      unawaited(session.stop());
      a.elapse(const Duration(seconds: 3));
      unawaited(set.close());
    });
  });

  test('OpenRouter shows mic activity and a failed transcription card, then journals both successful fallbacks', () {
    fakeAsync((a) {
      final clock = FakeClock(a), mic = _Mic(), journal = MemoryJournal(), h = Harness(a, []);
      var transcriptions = 0, translations = 0;
      final http = FakeHttp((r) {
        if (r.url.path.endsWith('transcriptions')) {
          if (++transcriptions < 4) return answer(503, ['fixture outage']);
          return answer(200, ['{"text":"Hello","language":"en"}']);
        }
        if (++translations == 1) return answer(503, ['fixture outage']);
        return answer(200, ['data: {"choices":[{"delta":{"content":"你好"},"finish_reason":"stop"}]}\n\n']);
      });
      final stages = liveStages(const Keys(openrouterApiKey: 'fixture-router'),
          const AppSettings(engine: EngineChoice.openrouterText), http: http);
      final s = Session(clock: clock, mic: mic, recognizer: stages.recognizer, translator: stages.translator,
          voice: stages.voice, sink: h.sink, journal: journal);
      unawaited(s.start());
      a.flushMicrotasks();
      void voice(int ms) => mic.input.add(Uint8List(ms * 32)..fillRange(0, ms * 32, 25));
      void quiet() => mic.input.add(Uint8List(700 * 32));
      voice(100);
      a.elapse(const Duration(seconds: 1));
      expect(s.book.partial?.text, 'Listening…');
      expect(http.requests, isEmpty);
      quiet(); // A short breath clears without calling STT.
      a.flushMicrotasks();
      expect(s.book.partial, isNull);
      voice(300);
      quiet();
      a.elapse(const Duration(seconds: 1));
      final missed = s.book.turns.single.sentences.single;
      expect((missed.heard, missed.state, missed.reason), ('', SentenceState.notTranslated, 'stt_failed'));
      expect((transcriptions, translations, s.book.partial), (2, 0, null));
      voice(300);
      quiet();
      a.elapse(const Duration(seconds: 2));
      expect(s.book.turns.last.sentences.last.translation, '你好');
      final traces = journal.traces('model_fallback');
      expect(traces.map((r) => r['stage']), ['stt', 'translation']);
      expect(traces.map((r) => r['answered_model']),
          [http.requests[3].json['model'], http.requests.last.json['model']]);
      expect(traces.every((r) => r['selected_model'] != r['answered_model']), isTrue);
      unawaited(s.stop());
      a.elapse(const Duration(seconds: 2));
      stages.close();
    });
  });

  test('OpenRouter includes only complete pairs from the last six context turns', () async {
    final http = FakeHttp((r) => answer(200, ['data: {"choices":[{"delta":{"content":"好"},"finish_reason":"stop"}]}'
        '\n\ndata: [DONE]\n\n']));
    final stages = liveStages(const Keys(openrouterApiKey: 'fixture'),
        const AppSettings(engine: EngineChoice.openrouterText), http: http);
    await stages.translator.translate(TranslationRequest(text: 'This one', from: Lang.en,
        context: [for (var i = 1; i <= 8; i++) ContextTurn(Lang.en, 'asked $i', '答$i'),
          const ContextTurn(Lang.en, '  \t', 'unpaired'), const ContextTurn(Lang.zh, '未完成', ' \n')],
        glossary: {})).drain<void>();
    final messages = (http.requests.single.json['messages'] as List<Object?>).cast<Map<String, Object?>>();
    expect(messages.skip(1).map((m) => m['content']), [
      for (var i = 5; i <= 8; i++) ...['asked $i', '答$i'], 'This one',
    ]);
    expect(messages.last['role'], 'user');
    stages.close();
  });

  test('retention removes expired and oldest audio alone and protects an active session', () {
    final dir = _fixture(), now = DateTime(2026, 12, 9);
    File make(String name, int age) {
      final f = File(joinPath(dir.path, name));
      f.parent.createSync(recursive: true);
      return f..writeAsBytesSync([1, 2, 3, 4])..setLastModifiedSync(now.subtract(Duration(days: age)));
    }
    final expired = make('session_old.wav', 15), oldest = make('session_b_audio/voice.wav', 8);
    final nested = make('session_a_audio/nested/old.wav', 18);
    final keep = make('session_c.wav', 1), active = make('session_active.wav', 20);
    final text = [for (final name in ['session_old.jsonl', 'session_old.md', 'session_b_audio/notes.md',
      'history.json', 'my.wav']) make(name, 30)];
    expect(recordingBytes(dir), 20);
    pruneRecordings(dir, now: now, maxBytes: 8, activeSessionId: 'session_active');
    expect([expired.existsSync(), oldest.existsSync(), keep.existsSync(), active.existsSync()],
        [false, false, true, true]);
    expect(nested.existsSync(), isFalse);
    expect(recordingBytes(dir), 8);
    expect(text.every((f) => f.existsSync()), isTrue);
  });

  test('pruning a running file journal preserves its source and clips until finish', () {
    final dir = _fixture(), journal = FileJournal(dir, 'session_active_fixture');
    journal.append({'type': 'session_start'});
    journal.startRecording(16000);
    journal.saveWav('s1', Uint8List(48), 24000);
    expect(recordingBytes(dir), 136);
    pruneRecordings(dir, maxBytes: 0);
    expect(recordingBytes(dir), 136);
    journal.finish();
    pruneRecordings(dir, maxBytes: 0);
    expect(recordingBytes(dir), 0);
    expect(journal.file.existsSync(), isTrue);
    expect(journal.audioDir.existsSync(), isFalse);
  });

  test('journal retry resumes after whole lines and a partial UTF-8 character', () {
    final dir = _fixture(), disk = _PartialDisk(), journal = FileJournal(dir, 'session_atomic_fixture', ops: disk);
    final rows = [for (final word in ['one', '你好', 'three', 'four']) {'type': 'trace', 'event': word}];
    journal.append(rows[0]);
    journal.append(rows[1]);
    final first = utf8.encode(jsonEncode(rows.first)).length + 1;
    disk..blocked = false..cut = first + utf8.encode('{"type":"trace","event":"').length + 1;
    journal.append(rows[2]);
    expect(journal.pendingLines, 3);
    journal.append(rows.last);
    expect(journal.pendingLines, 0);
    expect(journal.file.readAsLinesSync().map(jsonDecode), rows);
    journal.finish();
  });

  test('unknown prices preserve usage without publishing a zero charge', () {
    for (final engine in [EngineChoice.gemini4Live, EngineChoice.openrouterText]) {
      fakeAsync((a) {
        final stages = liveStages(const Keys(geminiApiKey: 'fixture', openrouterApiKey: 'fixture'),
            AppSettings(engine: engine), http: FakeHttp((_) => throw StateError('unexpected HTTP')));
        final h = Harness(a, [], prices: stages.prices);
        h.start();
        h.stop();
        expect(h.memory.record.end!['usage'], isNotNull);
        expect(h.memory.record.end!['cost_cny'], isNull);
        expect(h.memory.record.end!['cost_cny_per_min'], isNull);
        stages.close();
      });
    }
  });

  test('the live recording indicator reflects a file error', () {
    final dir = _fixture();
    fakeAsync((a) {
      final file = FileJournal(dir, 'session_fixture', ops: _FullDisk()), h = Harness(a, [], journal: file);
      h.start();
      expect(h.session.recordingActive, isTrue);
      h.run(0.11);
      expect(file.audioError, contains('disk full'));
      expect(h.session.recordingActive, isFalse);
      h.stop();
    });
  });
}
