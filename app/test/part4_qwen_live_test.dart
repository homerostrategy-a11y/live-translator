import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/audio/mixer.dart';
import 'package:live_translator_2/config/paths.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/turns.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import 'package:live_translator_2/providers/alibaba/qwen_live_set.dart';
import 'package:live_translator_2/providers/paired_live.dart';
import 'package:live_translator_2/providers/speech_to_speech.dart';
import 'package:live_translator_2/providers/transport.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/store/journal.dart';
import 'package:live_translator_2/ui/app.dart';
import 'package:live_translator_2/ui/controller.dart';
import 'package:live_translator_2/ui/home_controls.dart';
import 'package:live_translator_2/ui/theme.dart';

import 'app_smoke_test.dart' show wait;
import 'call_state_widget_test.dart' show TesterClock;
import 'fakes/fake_wire.dart';
import 'fakes/harness.dart' show FakeAudio, FakeClock, FakeMic, MemoryJournal, badSamples;
import 'part1_ui_skins_test.dart' show controllerFor, keyed, press;
import 'part3_bubbles_split_test.dart' show screen;
import 'fakes/json_map.dart';

part 'part10d_paired_cases.dart';
part 'stage11c_qwen_cases.dart';

const _model = 'qwen3.8-livetranslate-flash-realtime';
const _endpoint = AlibabaEndpoint('test-credential', workspaceId: 'test-workspace');
const _demo = EngineChoice.offlineDemo, _live = EngineChoice.qwenLive;
const _asr = 'conversation.item.input_audio_transcription';

void _event(FakeSocket s, String type, [Map<String, Object?> fields = const {}]) =>
    s.serve({'type': type, ...fields});

class _Wire {
  _Wire({bool created = true, this.onUpdate}) {
    sockets.onOpen = (s) {
      if (created) _event(s, 'session.created');
      s.onJson = (s, m) {
        if (m['type'] == 'session.update') {
          if (onUpdate != null) { onUpdate!(s); } else { _event(s, 'session.updated'); }
        }
        if (m['type'] == 'session.finish') _event(s, 'session.finished');
      };
    };
  }

  final FakeSockets sockets = FakeSockets();
  final void Function(FakeSocket)? onUpdate;
  final http = FakeHttp((_) => throw StateError('unexpected HTTP request'));

  QwenLiveSet stages({Map<String, String> glossary = const {}}) =>
      QwenLiveSet(_endpoint, http: http, open: sockets.open, glossary: glossary, stockVoice: ' ');

  FakeSocket to(String target) => sockets.opened.lastWhere((s) =>
      ((s.sent('session.update').single['session'] as JsonMap)['translation'] as JsonMap)['language'] == target);
}

void _heard(FakeSocket s, String id, String text, int start, int end, {bool completed = true}) {
  _event(s, 'input_audio_buffer.speech_started', {'item_id': id, 'audio_start_ms': start});
  _event(s, 'input_audio_buffer.speech_stopped', {'item_id': id, 'audio_end_ms': end});
  if (completed) _event(s, '$_asr.completed', {'item_id': id, 'transcript': text});
  _event(s, 'conversation.item.created', {
    'previous_item_id': id, 'item': {'id': 'out-$id', 'role': 'assistant'},
  });
}

void _reply(FakeSocket s, String id, String type, Object value) =>
    _event(s, 'response.$type', {'response_id': 'r-$id', 'item_id': 'out-$id',
      if (type.endsWith('delta')) 'delta': value else 'text': value});

void _done(FakeSocket s, String id, {int input = 7, int output = 11}) =>
    _event(s, 'response.done', {'response': {
      'id': 'r-$id', 'status': 'completed', 'output': [{'id': 'out-$id'}],
      'usage': {'input_tokens': input, 'output_tokens': output},
    }});

void _error(FakeSocket s, String code, {String? item}) => _event(s, 'error', {'error': {
  'code': code, 'message': 'test-credential at test-workspace', 'item_id': ?item,
}});

class _Journal extends MemoryJournal {
  final clips = <String, (int, Uint8List)>{};

  @override
  String? saveWav(String name, Uint8List pcm16, int sampleRate) {
    clips[name] = (sampleRate, Uint8List.fromList(pcm16));
    return super.saveWav(name, pcm16, sampleRate);
  }
}

class _Call {
  _Call(this.time, {FakeHttp? http, FakeMic? mic, void Function(FakeSocket)? onUpdate, QwenLiveSet? directions})
      : wire = _Wire(onUpdate: onUpdate) {
    stages = directions ?? QwenLiveSet(_endpoint, http: http ?? wire.http, open: wire.sockets.open);
    addTearDown(() => stages.close().ignore()); // Release workspace redactions even after a failed expectation.
    final clock = FakeClock(time);
    audio = FakeAudio(clock);
    final sink = MixerSink(backend: audio)..open(split: EarSplit.zhLeft);
    session = Session(clock: clock, mic: mic ?? FakeMic(), recognizer: stages.recognizer, translator: stages.translator,
        voice: stages.voice, prices: stages.prices, speedups: stages.speedups, deadlines: stages.deadlines,
        sink: sink, journal: journal, setup: stages.setup, smoothnessMode: PlaybackSmoothnessMode.instantStream);
    unawaited(session.start());
    tick(1000);
  }

  final FakeAsync time;
  final _Wire wire;
  final journal = _Journal();
  late final FakeAudio audio;
  late final QwenLiveSet stages;
  late final Session session;

  List<Sentence> get sentences => session.book.turns.expand((t) => t.sentences).toList();
  FakeSocket get english => wire.to('zh');
  FakeSocket get mandarin => wire.to('en');
  void tick([int ms = 0]) => time.elapse(Duration(milliseconds: ms));
  void stop() {
    unawaited(session.stop());
    tick(3000); // One grace for a voiced tail and another for any unfinished translation.
    unawaited(stages.close());
    expect(journal.finished, isTrue);
  }
}

CallRecord _readHistory(_Call c) {
  final dir = Directory.systemTemp.createTempSync('lt2_turn_fixture_');
  try {
    final file = File('${dir.path}/fixture.jsonl')..writeAsStringSync(c.journal.rows.map(jsonEncode).join('\n'));
    return CallRecord.read(file);
  } finally {
    dir.deleteSync(recursive: true);
  }
}

void main() {
  _pairedCases();
  _reliabilityCases();
  test('engine settings round-trip, old IDs and endpoint regions', () {
    expect(EngineChoice.values, [_live, EngineChoice.gemini4Live, EngineChoice.openrouterText, _demo]);
    expect(const AppSettings().toJson()['engine'], 'qwen_live');
    for (final raw in [null, '', 'deleted', 'alibaba_chain']) {
      expect(AppSettings.fromJson({'engine': raw}).engine, _live);
    }
    for (final raw in ['qwen_live', ' QWEN ', 'QwenLive']) {
      final s = AppSettings.fromJson({'engine': raw, 'translator': 'qwen-mt-flash'});
      expect(s.engine, _live);
      expect(s.toJson()['engine'], 'qwen_live');
      expect(s.toJson(), isNot(contains('translator')));
    }
    expect([_demo.shortLabel, _live.shortLabel], ['Demo', 'Qwen 3.8']);
    expect(const AlibabaEndpoint('').hostName, 'dashscope.aliyuncs.com');
    expect(const AlibabaEndpoint('', region: ' AP-SOUTHEAST-1 ').hostName, 'dashscope-intl.aliyuncs.com');
    expect(const AlibabaEndpoint('', workspaceHost: true, workspaceId: ' ws ', region: ' ').hostName,
        'ws.cn-beijing.maas.aliyuncs.com');
    expect(const AlibabaEndpoint('', workspaceHost: true, workspaceId: 'ws', region: 'ap-southeast-1').hostName,
        'ws.ap-southeast-1.maas.aliyuncs.com');
    expect(const AlibabaEndpoint('', host: 'override', region: 'ap-southeast-1').hostName, 'override');
  });

  test('both sockets configure once, invert and bound phrases, and commit by appending silence', () {
    fakeAsync((a) {
      final w = _Wire(), set = w.stages(glossary: {
        ' ': '空', 'empty': '', ' port ': ' 港口 ', for (var n = 1; n <= 200; n++) 'term$n': '词$n',
      });
      late RecognizerConnection conn;
      unawaited(set.recognizer.connect(firstSample: 1600).then((c) => conn = c));
      a.flushMicrotasks();
      expect(w.sockets.opened, hasLength(2));
      final events = <RecognizerEvent>[];
      conn.events.listen(events.add);
      final mic = Uint8List.fromList([1, 2, 3, 4]);
      conn.send(MicFrame(mic, 1600));
      conn.commit();
      for (final s in w.sockets.opened) { expect(s.sent('input_audio_buffer.append'), hasLength(2)); }
      a.elapse(const Duration(milliseconds: 165));
      for (final target in ['zh', 'en']) {
        final s = w.to(target);
        expect(s.url.toString(), 'wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=$_model');
        expect(s.headers, {'Authorization': 'Bearer test-credential', 'X-DashScope-WorkSpace': 'test-workspace'});
        _event(s, 'session.created');
        final phrases = target == 'zh'
            ? {'port': '港口', for (var i = 1; i < 200; i++) 'term$i': '词$i'}
            : {'港口': 'port', for (var i = 1; i < 200; i++) '词$i': 'term$i'};
        expect(s.sent('session.update').single['session'], {
          'output_modalities': ['text', 'audio'],
          'audio': {
            'input': {
              'format': {'type': 'pcm', 'sample_rate': 16000},
              'turn_detection': {'type': 'speaker_detection', 'threshold': 0.35, 'silence_duration_ms': 550},
            },
            'output': {'voice': 'Tina'},
          },
          'translation': {'language': target, 'corpus': {'phrases': phrases}},
          'enable_voice_clone': false, 'voice': 'Tina',
        });
        final sent = s.sent('input_audio_buffer.append').map((m) => base64Decode(m['audio'] as String)).toList();
        expect(sent.first, mic);
        expect(sent.skip(1), hasLength(12));
        expect(sent.skip(1).every((b) => b.length == 3200 && b.every((v) => v == 0)), isTrue);
        expect(s.sent('input_audio_buffer.commit'), isEmpty);
      }
      conn.send(MicFrame(Uint8List(3200), 1602));
      _heard(w.to('zh'), 'one', 'Hello', 1201, 1301);
      a.elapse(const Duration(seconds: 2));
      final sentence = events.whereType<FinalSentence>().single;
      expect((sentence.startSample, sentence.endSample), (1616, 3202));
      expect(w.sockets.opened.every((s) => s.sent('session.update').length == 1), isTrue);
      unawaited(conn.close());
      a.flushMicrotasks();
      unawaited(set.close());
      expect(w.sockets.opened.every((s) => s.closed && s.sent('session.finish').length == 1), isTrue);
      expect(w.http.closes, 1);
    });
  });

  test('two sides of a skipped replay interval keep their own recording boundaries', () {
    fakeAsync((a) {
      final w = _Wire(), set = w.stages(), finals = <FinalSentence>[];
      late RecognizerConnection conn;
      unawaited(set.recognizer.connect(firstSample: 1000).then((c) => conn = c));
      a.flushMicrotasks();
      conn.events.where((e) => e is FinalSentence).cast<FinalSentence>().listen(finals.add);
      conn.send(MicFrame(Uint8List(3200), 1000));
      conn.send(MicFrame(Uint8List(3200), 9000));
      _heard(w.to('zh'), 'before', 'Before', 0, 100);
      _heard(w.to('zh'), 'after', 'After', 100, 200);
      a.flushMicrotasks();
      expect(finals.map((f) => (f.startSample, f.endSample)), [(1000, 2600), (9000, 10600)]);
      unawaited(set.close());
      a.flushMicrotasks();
    });
  });

  test('configuration fallback at exactly 1500 ms still waits for session.updated', () {
    fakeAsync((a) {
      final w = _Wire(created: false, onUpdate: (_) {}), set = w.stages();
      RecognizerConnection? conn;
      unawaited(set.recognizer.connect(firstSample: 0).then((c) => conn = c));
      a.elapse(const Duration(milliseconds: 1499));
      expect(w.sockets.opened, hasLength(2));
      expect(w.sockets.opened.every((s) => s.sentJson.isEmpty), isTrue);
      a.elapse(const Duration(milliseconds: 1));
      expect(conn, isNull);
      for (final s in w.sockets.opened) {
        expect(s.sent('session.update'), hasLength(1));
        _event(s, 'session.updated');
      }
      a.flushMicrotasks();
      expect(conn, isNotNull);
      unawaited(set.close());
      a.flushMicrotasks();
      expect(w.sockets.opened.every((s) => s.closed), isTrue);
    });
  });

  for (final code in ['InvalidApiKey', 'Arrearage']) {
    test('$code closes both directions during setup and redacts credentials', () {
      fakeAsync((a) {
        var opened = 0;
        final w = _Wire(onUpdate: (s) {
          if (++opened == 2) _error(s, code);
        });
        final set = w.stages();
        Object? error;
        unawaited(set.recognizer.connect(firstSample: 0).then<void>((_) => fail('unexpected connection'),
            onError: (Object e) { error = e; }));
        a.flushMicrotasks();
        expect(error, isA<Refusal>());
        expect('$error', contains(code));
        expect('$error', isNot(anyOf(contains('test-credential'), contains('test-workspace'))));
        expect(w.sockets.opened.every((s) => s.closed), isTrue);
        unawaited(set.close());
      });
    });
  }

  test('a running refusal emits one typed close and closes its sibling', () {
    fakeAsync((a) {
      final w = _Wire(), set = w.stages(), events = <RecognizerEvent>[];
      unawaited(set.recognizer.connect(firstSample: 0).then((c) => c.events.listen(events.add)));
      a.flushMicrotasks();
      _error(w.to('en'), 'Arrearage');
      a.flushMicrotasks();
      final event = events.single as ConnectionClosed;
      expect(event.refusal?.text, contains('Arrearage'));
      expect(event.reason, isNot(anyOf(contains('test-credential'), contains('test-workspace'))));
      expect(w.sockets.opened.every((s) => s.closed), isTrue);
      unawaited(set.close());
      expect(secretTexts, isNot(contains('test-workspace')));
    });
  });

  test('missing session.updated times out at ten seconds and stops both sockets', () {
    fakeAsync((a) {
      final w = _Wire(onUpdate: (_) {}), set = w.stages();
      Object? failure;
      unawaited(set.connect(firstSample: 0).then<void>((_) => fail('unexpected connection'),
          onError: (Object e) { failure = e; }));
      a.elapse(const Duration(milliseconds: 9999));
      expect(failure, isNull);
      a.elapse(const Duration(milliseconds: 1));
      expect(failure, isA<ProviderError>());
      expect(w.sockets.opened.every((s) => s.closed), isTrue);
      unawaited(set.close());
    });
  });

  test('a late socket opener is closed when the sibling has already refused', () {
    fakeAsync((a) {
      final w = _Wire(onUpdate: (s) => _error(s, 'InvalidApiKey')), lateSocket = Completer<WireSocket>();
      var calls = 0;
      final set = QwenLiveSet(_endpoint, http: w.http, open: (url, h) =>
          ++calls == 1 ? w.sockets.open(url, h) : lateSocket.future);
      Object? failure;
      unawaited(set.connect(firstSample: 0).then<void>((_) => fail('unexpected connection'),
          onError: (Object e) { failure = e; }));
      a.flushMicrotasks();
      expect(failure, isA<Refusal>());
      final s = FakeSocket(Uri.parse('wss://fixture.invalid'), {});
      lateSocket.complete(s);
      a.flushMicrotasks();
      expect(s.closed, isTrue);
      expect(s.sentJson, isEmpty);
      unawaited(set.close());
    });
  });

  test('a dial that returns after its deadline closes the late socket and its ready sibling', () {
    fakeAsync((a) {
      final w = _Wire(), lateSocket = Completer<WireSocket>();
      var calls = 0;
      final set = QwenLiveSet(_endpoint, http: w.http, open: (url, h) =>
          ++calls == 1 ? w.sockets.open(url, h) : lateSocket.future);
      Object? failure;
      unawaited(set.connect(firstSample: 0).then<void>((_) => fail('unexpected connection'),
          onError: (Object e) { failure = e; }));
      a.elapse(const Duration(seconds: 10));
      expect(failure, isA<ProviderError>());
      expect(w.sockets.opened.single.closed, isTrue);
      final s = FakeSocket(Uri.parse('wss://fixture.invalid'), {});
      lateSocket.complete(s);
      a.flushMicrotasks();
      expect(s.closed, isTrue);
      expect(s.sentJson, isEmpty);
      unawaited(set.close());
    });
  });

  test('late consumers replay the exact response including its usage and audio', () async {
    final b = SpeechToSpeechBridge();
    final turns = [for (var n = 0; n < 17; n++) b.open()
      ..addText('a$n')..addText('answer$n', usage: const Usage(inputTokens: 5), whole: true)
      ..addAudio(Uint8List.fromList([n, 0]))..completeText()..completeAudio()];
    for (final n in [16, 0, 15]) {
      final text = await turns[n].text.toList();
      expect(text.map((u) => u.text), ['a$n', 'answer$n']);
      expect(text.last.usage?.inputTokens, 5);
      expect(await turns[n].audio.single, [n, 0]);
    }
    final open = b.open();
    final text = expectLater(open.text, emitsError(isA<StateError>()));
    final audio = expectLater(open.audio, emitsError(isA<StateError>()));
    b.closeAll(StateError('disconnected'));
    await Future.wait([text, audio]);
  });

  test('late replay includes the terminal error and keeps completed replies independent', () async {
    final turn = LiveTurnChannel()..addAudio(Uint8List.fromList([7, 8]))..fail(StateError('wire ended'));
    for (var i = 0; i < 2; i++) {
      await expectLater(turn.audio, emitsInOrder([[7, 8], emitsError(isA<StateError>()), emitsDone]));
    }
    final bridge = SpeechToSpeechBridge();
    final done = bridge.open()..addText('ok')..completeText()..completeAudio();
    bridge.closeAll(StateError('closed'));
    expect((await done.text.single).text, 'ok');
    await expectLater(done.audio, emitsDone);
  });

  test('bound stages deliver data and their terminal event in the same fake clock', () {
    fakeAsync((a) {
      for (final fails in [false, true]) {
        final bridge = SpeechToSpeechBridge(), turn = bridge.open();
        final text = <String>[], audio = <String>[];
        turn.text.listen((u) => text.add(u.text), onDone: () => text.add('done'),
            onError: (Object _) => text.add('error'), cancelOnError: true);
        turn.audio.listen((pcm) => audio.add('${pcm.length}'), onDone: () => audio.add('done'),
            onError: (Object _) => audio.add('error'), cancelOnError: true);
        a.flushMicrotasks();
        turn..addText('你好')..addAudio(Uint8List(2));
        if (fails) { turn.fail(StateError('failed')); } else { turn..completeText()..completeAudio(); }
        a.flushMicrotasks();
        expect(text, ['你好', fails ? 'error' : 'done']);
        expect(audio, ['2', fails ? 'error' : 'done']);
        bridge.closeAll();
      }
    });
  });

  test('two rapid identical finals retain their own text and PCM when the second finishes first', () {
    fakeAsync((a) {
      final c = _Call(a);
      _heard(c.english, 'a', 'OK', 50, 420);
      _heard(c.english, 'b', 'OK', 400, 720);
      for (final (id, text, sample) in [('b', '行', 22), ('a', '好', 11)]) {
        _reply(c.english, id, 'text.done', text);
        _reply(c.english, id, 'audio.delta', base64Encode([sample, 0]));
        _done(c.english, id);
      }
      c.tick(200);
      expect(c.sentences.map((s) => (s.heard, s.translation)), [('OK', '好'), ('OK', '行')]);
      expect(c.journal.clips['s1_voice']?.$2, [11, 0]);
      expect(c.journal.clips['s2_voice']?.$2, [22, 0]);
      c.stop();
    });
  });

  test('two early audio chunks preserve the completed hearing, figures and History title', () {
    fakeAsync((a) {
      final c = _Call(a), en = c.english;
      final first = Uint8List(480)..fillRange(0, 480, 0x11);
      final second = Uint8List(960)..fillRange(0, 960, 0x22);
      _event(en, 'input_audio_buffer.speech_started', {'item_id': 'a', 'audio_start_ms': 100});
      _event(en, 'input_audio_buffer.speech_stopped', {'item_id': 'a', 'audio_end_ms': 800});
      _event(en, 'conversation.item.created', {'previous_item_id': 'a', 'item': {'id': 'out-a', 'role': 'assistant'}});
      _reply(en, 'a', 'audio.delta', base64Encode(first));
      _event(en, '$_asr.delta', {'item_id': 'a', 'delta': 'Pay '});
      _reply(en, 'a', 'audio.delta', base64Encode(second));
      _event(en, '$_asr.completed', {'item_id': 'a', 'transcript': 'Pay 15 yuan.'});
      _event(en, 'response.audio_transcript.done', {'response_id': 'r-a', 'item_id': 'out-a', 'transcript': '请付15元。'});
      _done(en, 'a');
      c.tick(500);

      final s = c.sentences.single;
      expect(s.heard, 'Pay 15 yuan.');
      expect(s.translation, '请付15元。');
      expect(s.figures?.differ, isFalse);
      expect(s.state, SentenceState.played);
      expect(c.audio.pushes, 2);
      expect(c.audio.pushedMs, [30, 0]);
      expect(c.journal.clips['${s.id}_voice']?.$2, [...first, ...second]);
      c.stop();
      final record = c.journal.record;
      expect(record.sentences.single['heard_text'], 'Pay 15 yuan.');
      expect(record.summary.title, 'Pay 15 yuan.');
    });
  });

  for (final immediately in [true, false]) {
    test('authoritative fifty revises fifteen on the original card and in History (immediate=$immediately)', () {
      fakeAsync((a) {
        final c = _Call(a), en = c.english;
        _heard(en, 'price', '', 100, 800, completed: false);
        _event(en, '$_asr.text', {'item_id': 'price', 'text': 'fifteen'});
        _reply(en, 'price', 'text.done', '十五');
        _done(en, 'price');
        if (!immediately) {
          c.tick();
          expect((c.sentences.single.heard, c.sentences.single.figures?.differ), ('fifteen', false));
        }
        for (final text in ['fifty', 'fifty']) {
          _event(en, '$_asr.completed', {'item_id': 'price', 'transcript': text});
        }
        c.tick();
        final s = c.sentences.single;
        expect((s.heard, s.translation, s.figures?.differ), ('fifty', '十五', true));
        expect(c.journal.rows.where((row) => row['heard_revised'] == true).single['id'], s.id);
        c.stop();
        final row = _readHistory(c).sentences.single;
        expect((row['heard_text'], row['translated_text']), ('fifty', '十五'));
        expect((row['figures'] as JsonMap)['verdict'], 'differ');
      });
    });
  }

  for (final late in ['안녕하세요', '再见']) {
    test('late Qwen completion "$late" cannot replace a successful pinned hearing', () {
      fakeAsync((a) {
        final http = FakeHttp((_) => answer(200, ['{"choices":[{"message":{"content":"你好"}}]}']));
        final c = _Call(a, http: http), zh = c.mandarin;
        _heard(zh, 'a', '', 100, 700, completed: false);
        _event(zh, '$_asr.text', {'item_id': 'a', 'text': '안녕'});
        _reply(zh, 'a', 'text.done', 'Hello');
        _done(zh, 'a');
        c.tick(350);
        final s = c.sentences.single;
        expect((s.heard, s.translation, s.reheard), ('你好', 'Hello', true));
        _event(zh, '$_asr.completed', {'item_id': 'a', 'transcript': late});
        c.tick();
        expect(c.sentences.single, same(s));
        expect((s.heard, s.lang, s.translation), ('你好', Lang.zh, 'Hello'));
        expect(http.requests.map((r) => (r.json['asr_options'] as JsonMap)['language']), ['zh', null]);
        c.stop();
        expect(c.journal.record.sentences.single['heard_text'], '你好');
        expect(c.journal.rows.where((r) => r['heard_revised'] == true), isEmpty);
      });
    });
  }

  for (final late in ['안녕하세요', '[noise]']) {
    test('a decided Qwen hearing ignores the invalid completion "$late"', () {
      fakeAsync((a) {
        final c = _Call(a), zh = c.mandarin;
        _heard(zh, 'a', '', 100, 700, completed: false);
        _event(zh, '$_asr.text', {'item_id': 'a', 'text': '你好'});
        _reply(zh, 'a', 'text.done', 'Hello');
        _done(zh, 'a');
        _event(zh, '$_asr.completed', {'item_id': 'a', 'transcript': late});
        c.tick();
        expect((c.sentences.single.heard, c.sentences.single.translation), ('你好', 'Hello'));
        c.stop();
        expect(c.journal.record.sentences.single['heard_text'], '你好');
      });
    });
  }

  test('completed Mandarin at 100 ms wins pending arbitration with the original reply and no re-hearing', () {
    fakeAsync((a) {
      final c = _Call(a), zh = c.mandarin;
      _heard(zh, 'a', '', 100, 700, completed: false);
      _event(zh, '$_asr.text', {'item_id': 'a', 'text': '안녕', 'language': 'ko'});
      _reply(zh, 'a', 'text.done', 'Hello');
      _reply(zh, 'a', 'audio.delta', base64Encode([19, 0]));
      _done(zh, 'a');
      c.tick(100);
      expect(c.sentences, isEmpty);
      _event(zh, '$_asr.completed', {'item_id': 'a', 'transcript': '你好', 'language': 'zh'});
      c.tick();
      final s = c.sentences.single;
      expect((s.heard, s.lang, s.translation, s.reheard), ('你好', Lang.zh, 'Hello', false));
      expect((s.startSample, s.endSample), (1600, 11200));
      expect(c.session.book.partial, isNull);
      c.tick(1200);
      expect(c.journal.clips['s1_voice']?.$2, [19, 0]);
      expect(c.wire.http.requests, isEmpty);
      expect(c.journal.traces('rehear_request'), isEmpty);
      c.stop();
      final row = c.journal.record.sentences.single;
      expect((row['heard_text'], row['label'], row['off_pair']), ('你好', 'zh', null));
    });
  });

  test('a completed Mandarin transcript without a label supersedes the provisional Korean label', () {
    fakeAsync((a) {
      final c = _Call(a), zh = c.mandarin;
      _heard(zh, 'a', '', 100, 700, completed: false);
      _event(zh, '$_asr.text', {'item_id': 'a', 'text': '안녕', 'language': 'ko'});
      _reply(zh, 'a', 'text.done', 'Hello');
      _done(zh, 'a');
      c.tick(100);
      _event(zh, '$_asr.completed', {'item_id': 'a', 'transcript': '你好'});
      c.tick();
      expect((c.sentences.single.heard, c.sentences.single.translation), ('你好', 'Hello'));
      c.tick(350);
      expect(c.wire.http.requests, isEmpty);
      c.stop();
    });
  });

  test('a correction to a discarded same-span item cannot replace the winning numeric hearing', () {
    fakeAsync((a) {
      final c = _Call(a), en = c.english;
      for (final id in ['winner', 'duplicate']) {
        _heard(en, id, '', 100, 800, completed: false);
        _event(en, '$_asr.text', {'item_id': id, 'text': 'fifteen'});
        _reply(en, id, 'text.done', '十五');
        _done(en, id);
      }
      _event(en, '$_asr.completed', {'item_id': 'duplicate', 'transcript': 'five'});
      c.tick();
      expect(c.sentences.single.heard, 'fifteen');
      _event(en, '$_asr.completed', {'item_id': 'winner', 'transcript': 'fifty'});
      c.tick();
      expect((c.sentences.single.heard, c.sentences.single.figures?.differ), ('fifty', true));
      c.stop();
    });
  });

  test('a pending wrong-language fallback accepts one completion and ignores later input for the retired item', () {
    fakeAsync((a) {
      final w = _Wire(), set = w.stages(), finals = <String>[];
      unawaited(set.connect(firstSample: 0).then((conn) {
        conn.events.listen((e) { if (e is FinalSentence) finals.add(e.text); });
        conn.send(MicFrame(Uint8List(32000), 0));
      }));
      a.flushMicrotasks();
      final en = w.to('zh');
      _heard(en, 'wrong', '', 100, 400, completed: false);
      _event(en, '$_asr.delta', {'item_id': 'wrong', 'delta': 'Pay '});
      _reply(en, 'wrong', 'audio_transcript.delta', '付');
      _reply(en, 'wrong', 'text.delta', '款');
      _reply(en, 'wrong', 'audio_transcript.done', '付款');
      _reply(en, 'wrong', 'text.done', '付款');
      _event(en, 'response.audio.done', {'item_id': 'out-wrong', 'response_id': 'r-wrong'});
      _event(en, '$_asr.text', {'item_id': 'wrong', 'text': '请付款'});
      _done(en, 'wrong');
      _event(en, '$_asr.completed', {'item_id': 'wrong', 'transcript': 'Pay now'});
      _event(en, '$_asr.completed', {'item_id': 'wrong', 'transcript': 'Stale English'});
      _done(en, 'wrong');
      _heard(en, 'next', 'Next sentence', 550, 900);
      _done(en, 'next');
      a.flushMicrotasks();
      expect(finals, ['Pay now', 'Next sentence']);
      unawaited(set.close());
      a.flushMicrotasks();
    });
  });

  test('bilingual session streams each answer once, meters tokens, saves PCM and checks figures', () {
    fakeAsync((a) {
      final c = _Call(a);
      for (final s in c.wire.sockets.opened) {
        _heard(s, 'a', 'Pay 15 yuan.', 100, 800, completed: false);
        _reply(s, 'a', 'audio.delta', base64Encode([1, 2, 3]));
        _event(s, '$_asr.delta', {'item_id': 'a', 'delta': 'Pay '});
        _event(s, '$_asr.text', {'item_id': 'a', 'text': 'Pay 15', 'stash': ' yuan.'});
      }
      c.tick();
      expect(c.session.book.partial?.text, 'Pay 15 yuan.');
      for (final s in c.wire.sockets.opened) {
        _event(s, '$_asr.completed', {'item_id': 'a', 'transcript': 'Pay 15 yuan.'});
        _reply(s, 'a', 'audio_transcript.delta', '请付');
        _reply(s, 'a', 'audio.delta', base64Encode(Uint8List(4797)));
      }
      c.tick();
      final first = c.sentences.single;
      expect((first.lang, first.arriving, first.translation), (Lang.en, '请付', null));
      expect(c.audio.pushedMs, [99, 0]); // two chunks, each whole samples, duration rounded down per push
      _reply(c.english, 'a', 'audio_transcript.done', '请付50元。');
      _reply(c.english, 'a', 'text.done', 'duplicate transcript');
      for (final s in c.wire.sockets.opened) { _done(s, 'a'); }
      c.tick(500);
      expect((first.translation, first.state, first.figures?.differ), ('请付50元。', SentenceState.played, true));
      expect(c.journal.wavBytes['${first.id}_voice'], 4800);
      final (rate, pcm) = c.journal.clips['${first.id}_voice']!;
      expect(rate, 24000);
      expect(pcm, [1, 2, 3, ...Uint8List(4797)]);

      for (final s in c.wire.sockets.opened) {
        _heard(s, 'b', '明天几点见？', 1050, 1400);
        _reply(s, 'b', 'text.delta', 'What time');
      }
      c.tick();
      expect(c.sentences.last.arriving, 'What time');
      _reply(c.mandarin, 'b', 'audio.delta', base64Encode(Uint8List(9600)));
      _reply(c.mandarin, 'b', 'text.done', 'What time tomorrow?');
      _done(c.mandarin, 'b', input: 10, output: 16); // 3/5 more on this socket, 7/11 more on its peer.
      _done(c.english, 'b', input: 14, output: 22);
      c.tick(500);
      final second = c.sentences.last;
      expect(c.sentences, hasLength(2));
      expect((second.lang, second.translation, second.state), (Lang.zh, 'What time tomorrow?', SentenceState.played));
      expect(c.audio.pushedMs.last, 200);
      expect(c.journal.wavBytes['${second.id}_voice'], 9600);
      final usage = c.session.meter.totals;
      expect((usage.translate.inputTokens, usage.translate.outputTokens, usage.voiceRequests), (24, 38, 0));
      c.stop();
      expect(c.journal.rows.first['model'], _model);
      expect(c.journal.recorded, greaterThan(0));
    });
  });

  test('Qwen bills socket counter deltas once and delivers the same deltas to late-linked turns', () {
    fakeAsync((a) {
      final c = _Call(a);
      (int, int) tokens(Usage u) => (u.inputTokens, u.outputTokens);
      void turn(String id, int start, int input, int output) {
        final socket = c.english;
        _reply(socket, id, 'text.done', '你好');
        _done(socket, id, input: input, output: output);
        _heard(socket, id, 'Hello', start, start + 100); // Link the already completed output to its input.
        c.tick();
      }
      turn('a', 0, 100, 40);
      turn('b', 200, 220, 90);
      _done(c.english, 'a', input: 100, output: 40); // Late duplicate must not rewind either watermark.
      turn('c', 400, 310, 130);
      expect(c.sentences.map((s) => tokens(s.usage.translate)), [(100, 40), (120, 50), (90, 40)]);
      expect(tokens(c.session.meter.totals.translate), (310, 130));

      turn('d', 600, 12, 145); // Only the input counter reset.
      expect(tokens(c.sentences.last.usage.translate), (12, 15));
      c.english.drop();
      c.tick();
      turn('a', 0, 320, 150); // A fresh socket can reuse a response ID and start above either old counter.
      expect(tokens(c.sentences.last.usage.translate), (320, 150));
      expect(tokens(c.session.meter.totals.translate), (642, 295));
      c.stop();
      expect(c.journal.record.end!['cost_cny'], closeTo(0.06698, 0.0000001));
    });
  });

  test('audio can finish before the input final, digits have one owner, no audio gives text only', () {
    fakeAsync((a) {
      final c = _Call(a);
      for (final s in c.wire.sockets.opened) {
        _heard(s, 'a', '12', 0, 700, completed: false);
        _reply(s, 'a', 'text.done', '十二');
        _reply(s, 'a', 'audio.delta', base64Encode([1, 2, 3, 4]));
        _done(s, 'a');
        _event(s, '$_asr.completed', {'item_id': 'a', 'transcript': '12'});
      }
      c.tick(200);
      expect((c.sentences.single.lang, c.sentences.single.state), (Lang.en, SentenceState.played));
      expect(c.journal.wavBytes.values, [4]);
      for (final s in c.wire.sockets.opened) {
        _heard(s, 'b', '', 750, 1100, completed: false);
        _event(s, '$_asr.text', {'item_id': 'b', 'text': '谢谢'});
        _reply(s, 'b', 'text.delta', 'Thanks');
        _done(s, 'b');
      }
      c.tick();
      final second = c.sentences.last;
      expect((second.heard, second.translation, second.state), ('谢谢', 'Thanks', SentenceState.textOnly));
      expect(c.journal.traces('voice_request').where((e) => e['id'] == second.id), hasLength(1));
      c.stop();
    });
  });

  test('interleaved output IDs wait for their input link and late duplicates cannot close the next turn', () {
    fakeAsync((a) {
      final c = _Call(a), en = c.english;
      _event(en, 'input_audio_buffer.speech_started', {'item_id': 'a', 'audio_start_ms': 0});
      _event(en, 'input_audio_buffer.speech_stopped', {'item_id': 'a', 'audio_end_ms': 400});
      _event(en, '$_asr.completed', {'item_id': 'a', 'transcript': 'First message'});
      _heard(en, 'b', 'Second message', 500, 900);
      _reply(en, 'a', 'audio.delta', base64Encode([1, 2, 3]));
      _reply(en, 'b', 'text.done', '第二条');
      _reply(en, 'b', 'audio.delta', base64Encode([7, 8]));
      _done(en, 'b');
      _event(en, 'conversation.item.created', {'previous_item_id': 'a', 'item': {'id': 'out-a', 'role': 'assistant'}});
      _reply(en, 'a', 'audio.delta', base64Encode([4]));
      _reply(en, 'a', 'text.done', '第一条');
      _event(en, 'response.done', {'response': {'id': 'r-b', 'usage': {'input_tokens': 999}}});
      _event(en, 'response.done', {'response': {'id': 'r-a', 'usage': {'input_tokens': 5}}});
      c.tick(200);
      final turns = c.sentences;
      expect(turns.map((s) => s.translation), ['第一条', '第二条']);
      expect(c.journal.wavBytes['${turns.first.id}_voice'], 4);
      expect(c.journal.wavBytes['${turns.last.id}_voice'], 2);
      expect(c.session.meter.totals.translate.inputTokens, 12);
      c.stop();
    });
  });

  test('echo and direction filters cannot leave an answer for a later identical sentence', () {
    fakeAsync((a) {
      final c = _Call(a);
      _heard(c.english, 'a', 'Good morning', 100, 800);
      _reply(c.english, 'a', 'text.done', '大家早上好');
      _reply(c.english, 'a', 'audio.delta', base64Encode(Uint8List(24000)));
      _done(c.english, 'a');
      c.tick(300);
      _heard(c.mandarin, 'echo', '大家早上好', 1050, 1200);
      _reply(c.mandarin, 'echo', 'text.done', 'Echo');
      _done(c.mandarin, 'echo');
      c.tick(700);
      c.session.setDirectionFilter(DirectionFilter.you);
      _heard(c.mandarin, 'filtered', '晚上好', 1600, 1900);
      _reply(c.mandarin, 'filtered', 'text.done', 'Filtered');
      _done(c.mandarin, 'filtered');
      c.tick(400);
      c.session.setDirectionFilter(DirectionFilter.both);
      _heard(c.mandarin, 'real', '晚上好', 2050, 2300);
      _reply(c.mandarin, 'real', 'text.done', 'Good evening');
      _done(c.mandarin, 'real');
      c.tick();
      expect(c.journal.traces('ignored').map((e) => e['reason']), ['echo', 'direction_filter']);
      expect(c.sentences.map((s) => s.translation), ['大家早上好', 'Good evening']);
      c.stop();
    });
  });

  for (final reconnect in [false, true]) {
    test('an earlier hearing survives a faster opposite final (reconnect: $reconnect)', () {
      fakeAsync((a) {
        final c = _Call(a);
        _event(c.english, 'input_audio_buffer.speech_started', {'item_id': 'slow', 'audio_start_ms': 100});
        _event(c.english, '$_asr.text', {'item_id': 'slow', 'text': 'First'});
        _heard(c.mandarin, 'fast', '好的', 600, 900);
        _reply(c.mandarin, 'fast', 'text.done', 'Okay');
        _done(c.mandarin, 'fast');
        c.tick();
        expect(c.sentences.single.translation, 'Okay');
        if (reconnect) {
          c.english.drop();
          c.tick(90); // Let the paced replay reach the wire before the next live microphone frame.
          // Replay 100..600 and 900..1000 ms, omitting the accepted 600..900 ms of microphone audio.
          expect(c.english.audioBytes, 600 * 32);
        }
        _heard(c.english, 'slow', 'First question', reconnect ? 0 : 100, reconnect ? 300 : 400);
        _reply(c.english, 'slow', 'text.done', '第一个问题');
        _done(c.english, 'slow');
        c.tick();
        expect(c.sentences.map((s) => (s.heard, s.translation)), [('First question', '第一个问题'), ('好的', 'Okay')]);
        expect((c.sentences.first.startSample, c.sentences.first.endSample), (1600, 6400));
        expect(c.session.link.confirmed, 14400);
        c.stop();
      });
    });
  }

  test('a standalone item rejection preserves heard text without a completion or response.done', () => fakeAsync((a) {
    final c = _Call(a), en = c.english;
    _heard(en, 'input', '', 100, 700, completed: false);
    _event(en, '$_asr.text', {'item_id': 'input', 'text': 'One moment'});
    c.tick();
    expect(c.session.book.partial?.text, 'One moment');
    _error(en, 'data_inspection_failed', item: 'input');
    c.tick();
    expect(c.session.book.partial, isNull);
    final s = c.sentences.single;
    expect((s.heard, s.translation, s.state), ('One moment', null, SentenceState.notTranslated));
    expect(c.session.reconnects, 0);
    c.stop();
    final row = c.journal.record.sentences.single;
    expect((row['heard_text'], row['state']), ('One moment', 'not_translated'));
  }));

  test('nonfatal item error closes its early voice, a dropped socket reopens both from the ring', () {
    fakeAsync((a) {
      final c = _Call(a), old = c.wire.sockets.opened.toList();
      _heard(c.english, 'a', 'One moment', 100, 700);
      _reply(c.english, 'a', 'audio.delta', base64Encode(Uint8List(4800)));
      c.tick();
      _error(c.english, 'BadItem', item: 'out-a');
      c.tick(200);
      expect(c.sentences.single.state, SentenceState.notTranslated);
      expect(c.session.inFlight, 0);
      expect(c.wire.sockets.opened, hasLength(2));
      c.english.drop();
      c.tick(600);
      expect(c.session.reconnects, 1);
      expect(old.every((s) => s.closed), isTrue);
      expect(c.wire.sockets.opened, hasLength(4));
      expect(c.english.audioBytes, greaterThan(0));
      _heard(c.mandarin, 'next', '回来了', 100, 800);
      _reply(c.mandarin, 'next', 'text.done', 'Back again');
      _done(c.mandarin, 'next');
      c.tick();
      expect(c.sentences.last.translation, 'Back again');
      expect(c.sentences.last.startSample, greaterThanOrEqualTo(11200));
      c.stop();
    });
  });

  for (final (corrected, from, translation) in [('你好', Lang.zh, 'Hello'), ('Hello', Lang.en, '你好')]) {
    test('the pinned re-hearing binds the $from response to the corrected input', () {
      fakeAsync((a) {
        final http = FakeHttp((r) => answer(200, [jsonEncode({'choices': [
          {'message': {'content': corrected}},
        ]})]));
        final c = _Call(a, http: http);
        _heard(c.mandarin, 'left', 'ภาษาไทย', 100, 700);
        _reply(c.mandarin, 'left', 'text.done', 'Hello');
        _reply(c.mandarin, 'left', 'audio.delta', base64Encode([1, 2]));
        _done(c.mandarin, 'left');
        c.tick(); // the HTTP re-hearing can finish before the other socket reports this input
        _heard(c.english, 'right', 'ภาษาไทย', 160, 700); // the other VAD starts 60 ms later
        _reply(c.english, 'right', 'text.done', '你好');
        _reply(c.english, 'right', 'audio.delta', base64Encode([3, 4]));
        _done(c.english, 'right');
        c.tick();
        final s = c.sentences.single, request = http.requests.single;
        expect(request.json['model'], 'qwen3-asr-flash');
        expect((request.json['asr_options'] as JsonMap)['language'], 'zh');
        expect((s.lang, s.heard, s.translation, s.reheard), (from, corrected, translation, true));
        expect(c.journal.clips['${s.id}_voice']?.$2, from == Lang.zh ? [1, 2] : [3, 4]);
        c.stop();
      });
    });
  }

  test('a long active response keeps the final usage until its last audio chunk', () {
    fakeAsync((a) {
      final c = _Call(a);
      _heard(c.english, 'a', 'Please read the list', 100, 700);
      _reply(c.english, 'a', 'text.delta', '请读');
      for (var i = 0; i < 4; i++) {
        _reply(c.english, 'a', 'audio.delta', base64Encode(Uint8List(4800)));
        if (i == 1) _reply(c.english, 'a', 'text.done', '请读清单。');
        c.tick(5000);
      }
      _done(c.english, 'a', input: 12, output: 31);
      c.tick(200);
      final s = c.sentences.single;
      expect((s.state, s.translation, s.usage.translate.outputTokens), (SentenceState.played, '请读清单。', 31));
      expect(c.journal.wavBytes['${s.id}_voice'], 19200);
      c.stop();
    });
  });

  test('the six-second translation deadline cancels early playback and never retries its realtime turn', () {
    fakeAsync((a) {
      final c = _Call(a);
      _heard(c.english, 'a', 'Just a moment', 100, 700);
      _reply(c.english, 'a', 'audio.delta', base64Encode(Uint8List(4800)));
      c.tick(6000);
      final s = c.sentences.single;
      expect(s.state, SentenceState.notTranslated);
      expect(s.usage.translateRequests, 1);
      expect(c.session.voicing.length, 0);
      final pushes = c.audio.pushes;
      _reply(c.english, 'a', 'audio.delta', base64Encode(Uint8List(4800)));
      _reply(c.english, 'a', 'text.done', '稍等');
      _done(c.english, 'a');
      c.tick();
      expect((s.translation, s.state, c.audio.pushes), ('稍等', SentenceState.textOnly, pushes));
      c.stop();
    });
  });

  for (final (size, scale) in [(const Size(360, 640), 1.0), (const Size(320, 568), 2.0),
      (const Size(1280, 800), 1.0)]) {
    testWidgets('Models, saved choice and home summary at $size × $scale', (tester) async {
      screen(tester, size, scale: scale);
      final c = controllerFor(tester);
      c..saveKey('fixture-key')..setEngine(_demo);
      await tester.pumpWidget(LiveTranslatorApp(controller: c));
      final wide = size.width > 800;
      final home = find.byType(wide ? ControlSidebar : CompactTopStrip);
      expect(find.descendant(of: home, matching: find.text('Offline Demo')), findsOneWidget);
      await press(tester, wide ? find.textContaining('Settings, Models & Glossary') : keyed('strip-engine-pill'));
      expect(find.text('Recognizer'), findsNothing);
      expect(tester.widget<Text>(keyed('what-runs-title')).data, 'Next Start runs: Offline Demo');
      await press(tester, keyed('engine-picker'));
      expect(tester.takeException(), isNull);
      final qwen = find.text('Qwen 3.8 LiveTranslate (Alibaba · no VPN needed in China)').last;
      expect(qwen.hitTestable(), findsOneWidget);
      await press(tester, qwen);
      expect(tester.widget<Text>(keyed('what-runs-title')).data, 'Next Start runs: Qwen 3.8 LiveTranslate');
      expect(tester.widget<Text>(keyed('what-runs-detail')).data, '$_model · cn-beijing');
      expect(find.text('Recognizer'), findsNothing);
      for (final text in ['Key saved', 'Model: $_model', 'Region: cn-beijing', 'Your voice to them: Stock voice (Tina)',
          'Their voice to you: Stock voice (Tina)']) {
        expect(find.text(text), findsOneWidget);
      }
      expect(find.text('Recheck'), findsNothing);
      expect(c.settingsStore.load().engine, _live);
      await press(tester, keyed('close-settings-sheet'));
      final homeTitle = wide ? 'Qwen 3.8 LiveTranslate' : 'Qwen 3.8';
      expect(find.descendant(of: home, matching: find.text(homeTitle)), findsOneWidget);
      await press(tester, wide ? find.textContaining('Settings, Models & Glossary') : keyed('strip-engine-pill'));
      await press(tester, keyed('engine-picker'));
      final menu = find.byType(ListView).last;
      final demo = find.descendant(of: menu, matching: find.text('Offline Demo (No network, no sound)')).hitTestable();
      for (var i = 0; i < 6 && demo.evaluate().isEmpty; i++) {
        await tester.drag(menu, const Offset(0, -120));
        await tester.pumpAndSettle();
      }
      expect(demo, findsOneWidget);
      await tester.tap(demo);
      await tester.pumpAndSettle();
      expect(find.text('Recognizer'), findsNothing);
      expect(c.settingsStore.load().engine, _demo);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('missing Qwen key shows the selected engine and links to Keys', (tester) async {
    screen(tester, const Size(360, 640));
    final c = controllerFor(tester)..setEngine(_live);
    await tester.pumpWidget(LiveTranslatorApp(controller: c));
    await press(tester, keyed('strip-engine-pill'));
    expect(tester.widget<Text>(keyed('what-runs-title')).data, 'Next Start runs: Qwen 3.8 LiveTranslate');
    await press(tester, find.text('Add the Alibaba key'));
    expect(keyed('key-field'), findsOneWidget);
  });

  testWidgets('a write failure keeps the saved engine selected and explains the error', (tester) async {
    screen(tester, const Size(360, 640));
    var diskFull = true;
    final c = controllerFor(tester, ops: FileOps(pause: (_) {}, beforeAttempt: (_) {
      if (diskFull) throw const FileSystemException('disk full (fake)');
    }));
    await tester.pumpWidget(LiveTranslatorApp(controller: c));
    await press(tester, keyed('strip-engine-pill'));
    await press(tester, keyed('engine-picker'));
    await press(tester, find.text('Offline Demo (No network, no sound)').last);
    expect(tester.widget<DropdownButton<EngineChoice>>(keyed('engine-picker')).value, _live);
    expect(find.textContaining('disk full (fake)'), findsOneWidget);
    expect(c.settingsStore.load().engine, _live);
    diskFull = false;
    await press(tester, keyed('engine-picker'));
    await press(tester, find.text('Offline Demo (No network, no sound)').last);
    diskFull = true;
    await press(tester, find.text("Record each call's microphone audio"));
    final message = find.textContaining('disk full (fake)');
    expect(tester.widget<Text>(message).style?.color, AppTheme.of(tester.element(message)).errorText);
  });

  testWidgets('keyed Start uses both realtime sockets and snapshots the running engine', (tester) async {
    screen(tester, const Size(360, 640));
    final dir = Directory.systemTemp.createTempSync('lt2_qwen_fixture_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final clock = TesterClock(tester), w = _Wire();
    late final AppController c;
    c = AppController(paths: AppPaths.inFolder(dir, Directory('${dir.path}/journals')), clock: clock,
        backend: FakeAudio(clock), mic: (_) => FakeMic()..silenced = true, windows: true,
        stages: (k, s) => liveStages(k, s, glossary: c.glossary, open: w.sockets.open, http: w.http));
    c..saveKey('fixture-key')..saveGlossary({'port': '港口'})..setEngine(_live);
    await tester.pumpWidget(LiveTranslatorApp(controller: c));
    await press(tester, keyed('start-stop'));
    expect(w.sockets.forModel(_model), hasLength(2));
    for (final target in ['zh', 'en']) {
      final config = w.to(target).sent('session.update').single['session'] as JsonMap;
      expect((config['translation'] as JsonMap)['corpus'], {
        'phrases': target == 'zh' ? {'port': '港口'} : {'港口': 'port'},
      });
    }
    expect(w.http.warms, isEmpty);
    expect(c.session!.voice, isA<BoundTurnVoice>());
    expect(c.session!.speedups.earlyTranslation, isFalse);
    expect(c.session!.deadlines.translate.inSeconds, 6);
    expect(c.session!.deadlines.firstAudio.inSeconds, 6);
    c.setEngine(_demo);
    await tester.pump();
    expect(tester.widget<Text>(keyed('strip-engine-title')).data, 'Qwen 3.8');
    tester.view.physicalSize = const Size(1280, 800);
    await tester.pump();
    expect(find.text('Running now'), findsOneWidget);
    expect(find.descendant(of: find.byType(ControlSidebar), matching: find.text('Qwen 3.8 LiveTranslate')),
        findsOneWidget);
    await press(tester, keyed('start-stop'));
    await wait(tester, 0.3);
    expect(c.running, isFalse);
    expect(find.descendant(of: find.byType(ControlSidebar), matching: find.text('Offline Demo')),
        findsOneWidget);
    await press(tester, keyed('start-stop'));
    expect(c.activeEngine, isNull);
    expect(find.text('Offline Demo'), findsOneWidget);
    await press(tester, keyed('start-stop'));
    await wait(tester, 2);
  });
}
