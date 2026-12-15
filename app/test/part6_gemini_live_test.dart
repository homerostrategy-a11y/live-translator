import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/audio/mixer.dart';
import 'package:live_translator_2/config/keys.dart';
import 'package:live_translator_2/config/paths.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/turns.dart';
import 'package:live_translator_2/providers/google/gemini_live.dart';
import 'package:live_translator_2/providers/google/gemini_live_set.dart';
import 'package:live_translator_2/providers/speech_to_speech.dart';
import 'package:live_translator_2/providers/transport.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/store/history.dart';
import 'package:live_translator_2/store/journal.dart';
import 'package:live_translator_2/ui/app.dart';
import 'package:live_translator_2/ui/controller.dart';
import 'package:live_translator_2/ui/home_controls.dart';

import 'app_smoke_test.dart' show wait;
import 'call_state_widget_test.dart' show TesterClock;
import 'fakes/fake_wire.dart';
import 'fakes/harness.dart' show FakeAudio, FakeClock, FakeMic, MemoryJournal;
import 'part1_ui_skins_test.dart' show keyed;
import 'part3_bubbles_split_test.dart' show screen;
import 'part5_voice_keys_test.dart' show press;

const _engine = EngineChoice.gemini4Live;
const _model = 'gemini-4-live-translate';
const _title = 'Gemini 4 Live Translate';
const _profile = Keys(geminiApiKey: ' google+/ ?=id ', apiKey: 'test-ali',
    workspaceId: 'fixture/workspace', openrouterApiKey: 'test-router');
const _location = 'Google does not serve the location this connection comes from. '
    'Switch to Qwen 3.8 in Settings > Models.';
const _kore = {'voiceConfig': {'prebuiltVoiceConfig': {'voiceName': 'Kore'}}};

Map<String, Object?> _generation(FakeSocket s) =>
    (s.sentJson.first['setup'] as Map<String, Object?>)['generationConfig'] as Map<String, Object?>;
void _content(FakeSocket s, Map<String, Object?> fields) => s.serve({'serverContent': fields});
void _heard(FakeSocket s, String text, {String? lang, bool finished = false}) => _content(s, {
  'inputTranscription': {'text': text, 'languageCode': ?lang, if (finished) 'finished': true},
});
void _output(FakeSocket s, String text) => _content(s, {'outputTranscription': {'text': text}});
void _audio(FakeSocket s, List<int> pcm) => _content(s, {'modelTurn': {'parts': [
  {'inlineData': {'data': base64Encode(pcm), 'mimeType': 'audio/pcm;rate=24000'}},
]}});
void _complete(FakeSocket s) => _content(s, {'turnComplete': true});
void _reply(FakeSocket s, String text, int sample) {
  _output(s, text);
  _audio(s, [sample, 0]);
  _complete(s);
}
Map<String, Object?> _packet(List<int> data) => {
  'realtimeInput': {'audio': {'mimeType': 'audio/pcm;rate=16000', 'data': base64Encode(data)}},
};

class _Google {
  _Google({this.ack = true}) {
    sockets.onOpen = (s) => s.onJson = (_, m) {
      if (m.containsKey('setup') && ack) s.serve(utf8.encode('{"setupComplete":{}}'));
    };
  }
  bool ack;
  final sockets = FakeSockets();
  FakeSocket to(String target) => sockets.opened.lastWhere((s) =>
      (_generation(s)['translationConfig'] as Map<String, Object?>)['targetLanguageCode'] == target);
  GeminiLiveSet set() => GeminiLiveSet(_profile, open: sockets.open);
}

class _Journal extends MemoryJournal {
  final clips = <String, (int, Uint8List)>{};
  @override
  String? saveWav(String name, Uint8List pcm16, int sampleRate) {
    clips[name] = (sampleRate, Uint8List.fromList(pcm16));
    return super.saveWav(name, pcm16, sampleRate);
  }
}

/// Delivers voiced and quiet frames on the recording's sample clock.
class _FrameMic implements MicSource {
  _FrameMic(this.time, {this.frameMs = 80});
  final FakeAsync time;
  final int frameMs;
  late StreamController<Uint8List> _stream;
  @override
  Future<Stream<Uint8List>> start() async => (_stream = StreamController<Uint8List>()).stream;
  @override
  Future<void> stop() async { unawaited(_stream.close()); }

  void buffered(int samples, int level) {
    final pcm = Int16List(samples)..fillRange(0, samples, level);
    _stream.add(pcm.buffer.asUint8List());
    time.flushMicrotasks();
  }

  void frames(int count, int level) {
    final samples = frameMs * 16, data = ByteData(samples * 2);
    for (var i = 0; i < samples; i++) { data.setInt16(2 * i, i.isEven ? level : -level, Endian.little); }
    for (var i = 0; i < count; i++) {
      time.elapse(Duration(milliseconds: frameMs));
      _stream.add(data.buffer.asUint8List());
      time.flushMicrotasks();
    }
  }
}

class _Conversation {
  _Conversation(this.time, {MicSource? mic, FileJournal? recording}) {
    final clock = FakeClock(time);
    audio = FakeAudio(clock);
    final set = stages;
    session = Session(clock: clock, mic: mic ?? FakeMic(),
        sink: MixerSink(backend: audio)..open(split: EarSplit.zhLeft),
        recognizer: set, translator: set.translator, voice: set.voice, prices: set.prices, setup: set.setup,
        speedups: set.speedups, deadlines: set.deadlines, journal: recording ?? journal,
        smoothnessMode: PlaybackSmoothnessMode.instantStream);
    unawaited(session.start());
    tick(500);
  }
  final FakeAsync time;
  final wire = _Google(), journal = _Journal();
  late final GeminiLiveSet stages = wire.set();
  late final Session session;
  late final FakeAudio audio;
  List<Sentence> get sentences => session.book.turns.expand((t) => t.sentences).toList();
  FakeSocket get en => wire.to('zh-Hans');
  FakeSocket get zh => wire.to('en');
  void tick([int ms = 0]) => time.elapse(Duration(milliseconds: ms));
  void stop() {
    unawaited(session.stop());
    tick(3000);
    unawaited(stages.close());
    expect(session.stopped, isTrue);
    if (session.journal == journal) expect(journal.finished, isTrue);
  }
}

AppPaths _fixtures() {
  final dir = Directory.systemTemp.createTempSync('lt2_gemini_fixture_');
  addTearDown(() => dir.deleteSync(recursive: true));
  File file(String name) => File('${dir.path}/$name');
  return AppPaths(settings: file('prefs.json'), ownKeys: file('credentials.json'), glossary: file('terms.json'),
      sessionsDir: Directory('${dir.path}/output'));
}

void main() {
  for (final silentFrames in [1, 25]) {
    test('History Heard keeps the spoken Okay after ${silentFrames * 80} ms of network delay', () {
      fakeAsync((a) {
        final mic = _FrameMic(a), recording = FileJournal(_fixtures().sessionsDir, 'gemini_fixture');
        final c = _Conversation(a, mic: mic, recording: recording);
        mic.frames(10, 3072); // The known 800 ms of synthetic speech begins at recording sample zero.
        mic.frames(silentFrames, 0);
        _content(c.en, {'inputTranscription': {'text': 'Okay.'}, 'turnComplete': true});
        c.tick();
        c.stop();
        final history = HistoryIndex(recording.dir), call = history.load(recording.callId)!;
        final sentence = call.sentences.single;
        final start = sentence['start_sample'] as int, end = sentence['end_sample'] as int;
        expect(sentence['heard_text'], 'Okay.');
        expect(start, 0, reason: 'recorded span $start..$end');
        expect(end, inInclusiveRange(12800, 16000));
        final wav = File(history.audioPath(call.start['recording'] as String));
        final clip = readWavSlice(wav, start, end)!; // The same on-disk slice used by Heard.
        expect((clip.sampleRate, clip.pcm16.length), (16000, (end - start) * 2));
        final pcm = ByteData.sublistView(clip.pcm16);
        expect(Iterable.generate(12800, (i) => i).every((i) =>
            pcm.getInt16(2 * i, Endian.little) == (i.isEven ? 3072 : -3072)), isTrue);
      });
    });
  }

  for (final otherLane in [false, true]) {
    test('delayed first transcript and streaming second transcript keep separate speech on otherLane=$otherLane', () {
      fakeAsync((a) {
        final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
        mic.frames(10, 4096); // First speech 0..12800.
        mic.frames(6, 0);
        mic.frames(2, 6000); // Second speech starts at 20480, before Google reports the first.
        _heard(c.en, 'First');
        c.tick();
        mic.frames(1, 6000);
        _heard(c.en, ' reply');
        _complete(c.en);
        c.tick();
        final second = otherLane ? c.zh : c.en;
        _heard(second, otherLane ? '你好' : 'Second');
        c.tick();
        mic.frames(3, 6000);
        _heard(second, otherLane ? '朋友' : ' reply');
        c.tick();
        mic.frames(2, 6000); // Speech continues through sample 30720.
        mic.frames(12, 0);
        _complete(second);
        c.tick();
        final heard = c.sentences;
        expect(heard.map((s) => s.heard), ['First reply', otherLane ? '你好朋友' : 'Second reply']);
        expect(heard.first.startSample, 0);
        expect(heard.first.endSample, inInclusiveRange(12800, 15360));
        expect(heard.last.startSample, 17920); // Include 160 ms of pre-roll before the second onset.
        expect(heard.last.endSample, inInclusiveRange(30720, 33280));
        c.stop();
      });
    });
  }

  for (final settled in [false, true]) {
    test('History spans both sides of a 600 ms pause and leaves the third stretch for Where, settled=$settled', () {
      fakeAsync((a) {
        final mic = _FrameMic(a, frameMs: 40), c = _Conversation(a, mic: mic);
        mic.frames(5, 3000); // Meet me: samples 0..3200.
        _heard(c.en, 'Meet me');
        mic.frames(15, 0);
        mic.frames(5, 4000); // at the station: 12800..16000.
        if (settled) {
          _output(c.en, '在车站');
          c.tick(300);
          expect(c.sentences.single.heard, 'Meet me');
        }
        _heard(c.en, ' at the station.', finished: true);
        _output(c.en, settled ? '见我' : '在车站见我');
        _complete(c.en);
        c.tick();
        expect(c.session.link.confirmed, 16000);
        expect(c.session.book.turns.single.endSample, 16000);
        mic.frames(50, 0);
        mic.frames(5, 5000); // Where are you: 48000..51200, with 2560 samples of pre-roll.
        _heard(c.en, 'Where are you?', finished: true);
        _output(c.en, '你在哪里？');
        _complete(c.en);
        c.tick();
        expect(c.sentences.map((s) => (s.heard, s.startSample, s.endSample)), [
          ('Meet me at the station.', 0, 16000), ('Where are you?', 45440, 51200),
        ]);
        c.stop();
        expect(c.journal.record.sentences.map((s) => (s['start_sample'], s['end_sample'])),
            [(0, 16000), (45440, 51200)]);
      });
    });
  }

  for (final question in [false, true]) {
    test('Mandarin pauses 600 ms before the reply starts, first phrase is a question=$question', () {
      fakeAsync((a) {
        final mic = _FrameMic(a, frameMs: 40), c = _Conversation(a, mic: mic);
        final first = question ? '准备好了吗？' : '请帮我';
        final reply = question ? 'Ready?' : 'Please help me book a flight for tomorrow.';
        mic.frames(5, 3000);
        _heard(c.zh, first);
        mic.frames(15, 0);
        mic.frames(5, 4000); // The second stretch is already recorded at reply start (12800..16000).
        _output(c.zh, reply);
        c.tick(300);
        expect(c.sentences.single.heard, first);
        _heard(c.zh, question ? '你在哪里？' : '订明天的机票。', finished: true);
        _complete(c.zh);
        c.tick();
        if (!question) {
          expect(c.session.link.confirmed, 16000);
          expect(c.session.book.turns.single.endSample, 16000);
          mic.frames(50, 0);
          mic.frames(5, 5000);
          _heard(c.zh, '你在哪里？', finished: true);
        }
        _reply(c.zh, 'Where are you?', 7);
        c.tick(200);
        expect(c.session.book.turns, hasLength(2));
        expect(c.sentences.map((s) => (s.heard, s.translation, s.startSample, s.endSample)), [
          (question ? first : '请帮我订明天的机票。', reply, 0, question ? 3200 : 16000),
          ('你在哪里？', 'Where are you?', question ? 12800 : 45440, question ? 16000 : 51200),
        ]);
        expect(c.journal.clips['s2_voice']?.$2, [7, 0]);
        c.stop();
      });
    });
  }

  test('Mandarin resumes after 720 ms before the reply and continues past its start on one card', () {
    fakeAsync((a) {
      final mic = _FrameMic(a, frameMs: 40), c = _Conversation(a, mic: mic);
      mic.frames(5, 3000);
      _heard(c.zh, '请帮我');
      mic.frames(18, 0);
      mic.frames(2, 4000); // Speech resumes at 14720, before the reply at 16000.
      _output(c.zh, 'Please help me book a flight for tomorrow.');
      mic.frames(8, 4000);
      expect(c.sentences.single.endSample, 3200);
      _heard(c.zh, '订明天的机票。', finished: true);
      _complete(c.zh);
      c.tick();
      expect(c.session.book.turns.single.heard, '请帮我订明天的机票。');
      final sentence = c.sentences.single;
      expect((sentence.startSample, sentence.endSample, c.session.link.confirmed), (0, 21120, 21120));
      expect(sentence.translation, 'Please help me book a flight for tomorrow.');
      c.stop();
    });
  });

  for (final settled in [false, true]) {
    test('a late station suffix extends through the second stretch only, settled=$settled', () {
      fakeAsync((a) {
        final mic = _FrameMic(a, frameMs: 40), c = _Conversation(a, mic: mic);
        mic.frames(5, 3000); // A 0..3200.
        _heard(c.en, 'Meet me');
        mic.frames(15, 0);
        mic.frames(5, 4000); // B 12800..16000.
        mic.buffered(1000, 0);
        _output(c.en, '在车站见我'); // Reply starts at sample 17000, before C.
        c.tick(settled ? 300 : 0);
        mic.buffered(8600, 0);
        mic.buffered(3200, 5000); // C 25600..28800, also after 600 ms of quiet.
        expect(c.sentences, hasLength(settled ? 1 : 0));
        _heard(c.en, ' at the station.', finished: true);
        c.tick();
        final first = c.sentences.single;
        expect((first.heard, first.startSample, first.endSample), ('Meet me at the station.', 0, 16000));
        expect(c.session.link.confirmed, 16000);
        _heard(c.en, 'Where are you?', finished: true);
        _complete(c.en);
        _reply(c.en, '你在哪里？', 7);
        c.tick(200);
        expect(c.sentences.map((s) => (s.heard, s.translation, s.startSample, s.endSample)), [
          ('Meet me at the station.', '在车站见我', 0, 16000),
          ('Where are you?', '你在哪里？', 25600, 28800),
        ]);
        c.stop();
        expect(c.journal.record.sentences.map((r) => (r['start_sample'], r['end_sample'])),
            [(0, 16000), (25600, 28800)]);
      });
    });
  }

  for (final (lang, quiet, reply, end, nextStart, nextEnd) in [
    (Lang.en, 0, '见我', 9600, 19840, 25600),
    (Lang.zh, 0, 'Please help me', 9600, 19840, 25600),
    (Lang.en, 12, '在车站', 14080, 24320, 30080),
    (Lang.zh, 12, 'Please help me', 14080, 24320, 30080),
    (Lang.en, 15, '在车站', 16000, 26240, 32000),
    (Lang.zh, 15, 'Please help me', 16000, 26240, 32000),
  ]) {
    test('a $lang suffix owns speech past reply settling with ${quiet * 40} ms of quiet', () {
      fakeAsync((a) {
        final mic = _FrameMic(a, frameMs: 40), c = _Conversation(a, mic: mic);
        final english = lang == Lang.en, socket = english ? c.en : c.zh;
        final first = english ? 'Meet me at the station.' : '请帮我订明天的机票。';
        final next = english ? 'Where are you?' : '你在哪里？', answer = english ? '你在哪里？' : 'Where are you?';
        mic.frames(5, 3000); // 0..3200.
        _heard(socket, english ? 'Meet me' : '请帮我');
        _output(socket, reply);
        if (quiet > 0) mic.frames(quiet, 0);
        mic.frames(quiet == 0 ? 10 : 5, 4000);
        expect(c.sentences.single.endSample, quiet == 0 ? 7040 : 3200);
        _heard(socket, english ? ' at the station.' : '订明天的机票。', finished: true);
        _complete(socket);
        c.tick();
        expect(c.session.link.confirmed, end);
        expect(c.session.book.turns.single.endSample, end);
        mic.frames(20, 0);
        mic.frames(5, 5000);
        _heard(socket, next, finished: true);
        _reply(socket, answer, 7);
        c.tick(200);
        expect(c.session.book.turns.map((t) => t.heard), [first, next]);
        expect(c.sentences.map((s) => (s.heard, s.translation, s.startSample, s.endSample)), [
          (first, reply, 0, end), (next, answer, nextStart, nextEnd),
        ]);
        c.stop();
        expect(c.journal.record.sentences.map((s) => (s['start_sample'], s['end_sample'])),
            [(0, end), (nextStart, nextEnd)]);
      });
    });
  }

  for (final (quiet, start, end) in [(16, 13440, 16640), (20, 16000, 19200)]) {
    test('a late lowercase suffix leaves speech after a ${quiet * 40} ms gap for the next hearing', () {
      fakeAsync((a) {
        final mic = _FrameMic(a, frameMs: 40), c = _Conversation(a, mic: mic);
        mic.frames(5, 3000);
        _heard(c.en, 'Meet me');
        _output(c.en, '在车站见我');
        mic.frames(quiet, 0);
        mic.frames(5, 4000);
        _heard(c.en, ' at the station.', finished: true);
        _complete(c.en);
        _heard(c.en, 'Where are you?', finished: true);
        _reply(c.en, '你在哪里？', 7);
        c.tick(200);
        expect(c.sentences.map((s) => (s.heard, s.translation, s.startSample, s.endSample)), [
          ('Meet me at the station.', '在车站见我', 0, 3200), ('Where are you?', '你在哪里？', start, end),
        ]);
        c.stop();
      });
    });
  }

  test('an empty final without a suffix leaves the next sentence its opening audio', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(3, 3000);
      _heard(c.en, 'Meet me');
      _reply(c.en, '见我', 5);
      c.tick();
      mic.frames(2, 5000);
      _heard(c.en, '', finished: true);
      c.tick();
      expect(c.session.link.confirmed, 3840);
      mic.frames(1, 5000);
      _heard(c.en, 'Where are you?', finished: true);
      _reply(c.en, '你在哪里？', 7);
      c.tick(200);
      expect(c.sentences.map((s) => (s.heard, s.startSample, s.endSample)), [
        ('Meet me', 0, 3840), ('Where are you?', 3840, 7680),
      ]);
      c.stop();
    });
  });

  test('a cumulative final that adds words extends only the first card through those words', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(3, 3000);
      _heard(c.en, 'Meet me');
      _reply(c.en, '在这里见我。', 5);
      c.tick();
      expect((c.sentences.single.heard, c.session.link.confirmed), ('Meet me', 3840));
      mic.frames(2, 4000);
      _heard(c.en, 'Meet me here.', finished: true);
      c.tick();
      expect((c.session.book.turns.single.endSample, c.session.link.confirmed), (6400, 6400));
      mic.frames(1, 5000);
      _heard(c.en, 'Where are you?', finished: true);
      _reply(c.en, '你在哪里？', 7);
      c.tick(200);
      expect(c.session.book.turns, hasLength(2));
      expect(c.sentences.map((s) => (s.heard, s.translation, s.startSample, s.endSample)), [
        ('Meet me here.', '在这里见我。', 0, 6400), ('Where are you?', '你在哪里？', 6400, 7680),
      ]);
      c.stop();
      expect(c.journal.record.sentences.map((s) => (s['start_sample'], s['end_sample'])),
          [(0, 6400), (6400, 7680)]);
    });
  });

  for (final (prefix, fragment, finished) in [
    ('Ready?', 'Ready?', true), ('Ready', '?', true), ('Ready', '?', false),
  ]) {
    test('"$fragment" after "$prefix" leaves the next question its opening audio, finished=$finished', () {
      fakeAsync((a) {
        final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
        mic.frames(3, 3000);
        _heard(c.en, prefix);
        _reply(c.en, '准备好了吗？', 5);
        c.tick();
        mic.frames(2, 4000);
        _heard(c.en, fragment, finished: finished);
        if (!finished) _heard(c.en, '', finished: true);
        c.tick();
        expect((c.sentences.single.heard, c.session.link.confirmed), ('Ready?', 3840));
        mic.frames(1, 4000);
        _heard(c.en, 'Where are you?', finished: true);
        _reply(c.en, '你在哪里？', 7);
        c.tick(200);
        expect(c.session.book.turns, hasLength(2));
        expect(c.sentences.map((s) => (s.heard, s.translation, s.startSample, s.endSample)), [
          ('Ready?', '准备好了吗？', 0, 3840), ('Where are you?', '你在哪里？', 3840, 7680),
        ]);
        c.stop();
      });
    });
  }

  test('an empty final claims the open resumption of an unfinished suffix', () {
    fakeAsync((a) {
      final mic = _FrameMic(a, frameMs: 40), c = _Conversation(a, mic: mic);
      mic.frames(5, 3000);
      _heard(c.en, 'Meet me');
      _output(c.en, '在车站见我');
      mic.frames(12, 0);
      mic.frames(5, 4000);
      _heard(c.en, ' at the station.');
      c.tick();
      expect((c.sentences.single.heard, c.session.link.confirmed), ('Meet me at the station.', 3200));
      _heard(c.en, '', finished: true);
      _complete(c.en);
      c.tick();
      expect(c.session.link.confirmed, 14080);
      mic.frames(20, 0);
      mic.frames(5, 5000);
      _heard(c.en, 'Where are you?', finished: true);
      _reply(c.en, '你在哪里？', 7);
      c.tick(200);
      expect(c.sentences.map((s) => (s.heard, s.startSample, s.endSample)), [
        ('Meet me at the station.', 0, 14080), ('Where are you?', 24320, 30080),
      ]);
      c.stop();
      expect(c.journal.record.sentences.map((s) => (s['start_sample'], s['end_sample'])),
          [(0, 14080), (24320, 30080)]);
    });
  });

  test('a split during continuous speech still allows one pause past reply start and leaves the next voice', () {
    fakeAsync((a) {
      final mic = _FrameMic(a, frameMs: 40), c = _Conversation(a, mic: mic);
      mic.frames(5, 3000);
      _heard(c.en, 'Meet');
      _output(c.en, '在车站见我');
      mic.frames(10, 3000);
      _heard(c.en, ' me');
      c.tick();
      expect(c.session.link.confirmed, 9600);
      mic.frames(15, 0);
      mic.frames(5, 4000); // B 19200..22400.
      mic.frames(10, 0);
      _heard(c.en, ' at the'); // B is closed and still the only resumption.
      c.tick();
      expect(c.session.link.confirmed, 22400);
      mic.frames(5, 5000); // C 28800..32000, only 400 ms after B.
      _heard(c.en, ' station.', finished: true);
      _complete(c.en);
      _heard(c.en, 'Where are you?', finished: true);
      _reply(c.en, '你在哪里？', 7);
      c.tick(200);
      expect(c.sentences.map((s) => (s.heard, s.startSample, s.endSample)), [
        ('Meet me at the station.', 0, 22400), ('Where are you?', 28800, 32000),
      ]);
      c.stop();
    });
  });

  test('two unclaimed stretches past reply start both stay available for later hearings', () {
    fakeAsync((a) {
      final mic = _FrameMic(a, frameMs: 40), c = _Conversation(a, mic: mic);
      mic.frames(5, 3000);
      _heard(c.en, 'Meet');
      _output(c.en, '在车站见我');
      mic.frames(10, 3000);
      _heard(c.en, ' me');
      mic.frames(15, 0);
      mic.frames(5, 4000);
      mic.frames(10, 0);
      mic.frames(5, 5000);
      _heard(c.en, ' at the station.', finished: true);
      _complete(c.en);
      c.tick();
      expect(c.session.link.confirmed, 9600);
      _heard(c.en, 'Where are you?', finished: true);
      _reply(c.en, '你在哪里？', 7);
      _heard(c.en, 'Hello', finished: true);
      _reply(c.en, '你好', 8);
      c.tick(200);
      expect(c.sentences.map((s) => (s.heard, s.startSample, s.endSample)), [
        ('Meet me at the station.', 0, 9600), ('Where are you?', 19200, 22400), ('Hello', 26240, 32000),
      ]);
      c.stop();
    });
  });

  test('without a reply boundary a delayed suffix can span one 600 ms pause but not a second one', () {
    fakeAsync((a) {
      final mic = _FrameMic(a, frameMs: 40), c = _Conversation(a, mic: mic);
      mic.frames(5, 3000);
      _heard(c.en, 'Meet me');
      for (final level in [4000, 5000]) {
        mic.frames(15, 0);
        mic.frames(5, level);
      }
      _heard(c.en, ' at the station.', finished: true);
      _reply(c.en, '在车站见我', 1);
      _heard(c.en, 'Where are you?', finished: true);
      _reply(c.en, '你在哪里？', 2);
      c.tick(200);
      expect(c.sentences.map((s) => (s.heard, s.endSample)), [
        ('Meet me at the station.', 16000), ('Where are you?', 28800),
      ]);
      c.stop();
    });
  });

  test('quiet PCM16 just below the RMS threshold does not move either end of a hearing', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(5, 491);
      mic.frames(2, 492); // 492 / 32768 is just above 0.015, including on the negative half-cycles.
      mic.frames(5, 491);
      _heard(c.en, 'Soft voice');
      _complete(c.en);
      c.tick();
      final s = c.sentences.single;
      expect(s.startSample, 3840);
      expect(s.endSample, inInclusiveRange(8960, 11520));
      c.stop();
    });
  });

  test('a delayed turnComplete cannot claim a new voice after a hearing used quiet-frame bounds', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(2, 0);
      _heard(c.en, 'Soft reply');
      c.tick();
      mic.frames(8, 0);
      mic.frames(4, 4000);
      _complete(c.en);
      _heard(c.zh, '大家好');
      _complete(c.zh);
      c.tick();
      expect(c.sentences.map((s) => (s.startSample, s.endSample)), [(1280, 2560), (10240, 17920)]);
      c.stop();
    });
  });

  test('an input backlog retains the most recent sixteen closed stretches in capture order', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      for (var i = 0; i < 19; i++) {
        mic.frames(1, 4000);
        mic.frames(5, 0);
      }
      mic.frames(1, 4000); // The next utterance is still open and has its own slot.
      for (final text in ['One', 'Two']) {
        _heard(c.en, text);
        _complete(c.en);
        c.tick();
      }
      expect(c.sentences.map((s) => s.startSample), [20480, 28160]);
      c.stop();
    });
  });

  test('Gemini selection persists, including legacy IDs, and needs just its own key', () {
    expect(EngineChoice.values.map((e) => e.label), [
      'Qwen 3.8 LiveTranslate (Alibaba · no VPN needed in China)', 'Gemini 4 Live Translate (Google · global)',
      'OpenRouter transcription (text only, no voice)', 'Offline Demo (No network, no sound)']);
    expect((_engine.id, _engine.title, _engine.shortLabel), ('gemini4_live', _title, 'Gemini 4'));
    for (final id in ['gemini4_live', ' GEMINI4 ', 'Gemini', 'gemini_live']) {
      final s = AppSettings.fromJson({'engine': id});
      expect(s.engine, _engine);
      expect(s.copyWith().toJson()['engine'], 'gemini4_live');
    }
    for (final (keys, expected) in [
      (const Keys(geminiApiKey: 'fixture'), [false, true, false, true]),
      (const Keys(apiKey: 'fixture'), [true, false, false, true]),
      (const Keys(openrouterApiKey: 'fixture'), [false, false, true, true]),
    ]) {
      expect(EngineChoice.values.map(keys.hasKeyFor), expected);
    }
  });

  test('Gemini needs both permissions on the shared mic in every direction', () {
    for (final self in [true, false]) {
      for (final other in [true, false]) {
        for (final rights in [true, false]) {
          final p = VoicePolicy(cloneSelfEnToZh: self, otherSpeakerConsent: other, selfRightsConfirmed: rights,
              selfVoiceId: 'enrollment-is-qwen-only');
          for (final (dir, expected) in [
            (DirectionFilter.both, [self && rights && other, self && rights && other]),
            (DirectionFilter.you, [self && rights && other, false]),
            (DirectionFilter.them, [false, self && rights && other]),
          ]) {
            expect([for (final lang in Lang.values) p.copiesGeminiVoice(lang, dir)], expected);
          }
        }
      }
    }
  });

  test('You mode sends Kore on the wire until the partner consents and returns to Kore on revocation', () {
    fakeAsync((a) {
      final wire = _Google();
      const self = VoicePolicy(cloneSelfEnToZh: true);
      const both = VoicePolicy(cloneSelfEnToZh: true, otherSpeakerConsent: true);
      final set = GeminiLiveSet(_profile, open: wire.sockets.open, voicePolicy: self,
          directionFilter: DirectionFilter.you);
      unawaited(set.connect(firstSample: 0));
      a.flushMicrotasks();
      expect(_generation(wire.to('zh-Hans'))['speechConfig'], _kore);
      set.updateVoicePolicy(both, DirectionFilter.you);
      a.flushMicrotasks();
      final copying = wire.to('zh-Hans');
      expect(_generation(copying).containsKey('speechConfig'), isFalse);
      expect(set.voiceConsents(Lang.en), {Lang.en, Lang.zh});
      set.updateVoicePolicy(self, DirectionFilter.you);
      expect(copying.closed, isTrue);
      a.flushMicrotasks();
      expect(_generation(wire.to('zh-Hans'))['speechConfig'], _kore);
      unawaited(set.close());
    });
  });

  test('both Google sockets wait for setup, prime once, frame audio and commit without moving sample bounds', () {
    fakeAsync((a) {
      final wire = _Google(ack: false), set = wire.set();
      final events = <RecognizerEvent>[];
      RecognizerConnection? connection;
      unawaited(set.connect(firstSample: 1472).then((c) {
        connection = c;
        c.events.listen(events.add);
      }));
      a.flushMicrotasks();
      expect(connection, isNull);
      expect(wire.sockets.opened, hasLength(2));
      final primer = _packet(Uint8List(32000));
      for (final target in ['zh-Hans', 'en']) {
        final s = wire.to(target);
        expect(s.url.toString(), 'wss://generativelanguage.googleapis.com/ws/'
            'google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent?key=google%2B%2F+%3F%3Did');
        expect(s.headers, isEmpty);
        expect(s.sentJson, [{'setup': {
          'model': 'models/$_model', 'generationConfig': {
            'responseModalities': ['AUDIO'], 'speechConfig': _kore,
            'translationConfig': {'targetLanguageCode': target, 'echoTargetLanguage': false},
          }, 'inputAudioTranscription': {'languageCodes': ['en', 'zh-Hans']}, 'outputAudioTranscription': {},
        }}]);
        s.serve(utf8.encode('{"setupComplete":{}}'));
        a.flushMicrotasks();
        expect(s.sentJson.last, primer);
      }
      expect(connection, isA<InterleavedRecognizerConnection>());
      connection!..send(MicFrame(Uint8List.fromList([3, 0, 4, 0]), 1472))..commit();
      for (final s in wire.sockets.opened) {
        s.serve({'setupComplete': {}});
        a.flushMicrotasks();
        expect(s.sentJson.skip(1), [primer, _packet([3, 0, 4, 0]), {'realtimeInput': {'audioStreamEnd': true}}]);
        s.serve(utf8.encode('{"serverContent":{"inputTranscription":{"text":"你好","languageCode":"zh-Hans"},'
            '"turnComplete":true}}'));
      }
      a.flushMicrotasks();
      final finalText = events.whereType<FinalSentence>().single;
      expect((finalText.text, finalText.label), ('你好', 'zh-Hans'));
      expect((finalText.startSample, finalText.endSample), (1472, 1474));
      expect(set.setup['endpoint_host'], 'generativelanguage.googleapis.com');
      expect(set.prices.models, {'recognizer': _model, 'translator': _model, 'voice': _model});
      for (final p in [set.prices.recognizer!, set.prices.translator!, set.prices.voice!]) {
        expect(p.cost(const Usage(inputTokens: 1000000, outputTokens: 1000000, characters: 10000, audioMs: 1000)), 0);
      }
      unawaited(set.close());
    });
  });

  test('setup deadline closes the ready sibling and releases a late dial without configuring it', () {
    fakeAsync((a) {
      final wire = _Google(), lateSocket = Completer<WireSocket>();
      var dials = 0;
      final set = GeminiLiveSet(_profile, open: (url, headers) =>
          ++dials == 1 ? wire.sockets.open(url, headers) : lateSocket.future);
      Object? error;
      unawaited(set.connect(firstSample: 0).then<void>((_) => fail('unexpected connection'),
          onError: (Object e) { error = e; }));
      a.elapse(const Duration(milliseconds: 9999));
      expect(error, isNull);
      a.elapse(const Duration(milliseconds: 1));
      expect(error, isA<ProviderError>());
      expect(wire.sockets.opened.single.closed, isTrue);
      final s = FakeSocket(Uri.parse('wss://fixture.invalid'), {});
      lateSocket.complete(s);
      a.flushMicrotasks();
      expect(s.closed, isTrue);
      expect(s.sentJson, isEmpty);
      unawaited(set.close());
    });
  });

  test('an opened socket without setupComplete fails at ten seconds', () {
    fakeAsync((a) {
      final wire = _Google(ack: false), set = wire.set();
      Object? error;
      unawaited(set.connect(firstSample: 0).then<void>((_) => fail('unexpected connection'),
          onError: (Object e) { error = e; }));
      a.elapse(const Duration(milliseconds: 9999));
      expect(error, isNull);
      a.elapse(const Duration(milliseconds: 1));
      expect(error, isA<ProviderError>());
      expect(wire.sockets.opened.every((s) => s.closed && s.sentJson.length == 1), isTrue);
      unawaited(set.close());
    });
  });

  test('revocation during setup closes the old sockets before a late dial can request copying', () {
    fakeAsync((a) {
      final w = _Google(ack: false), delayed = Completer<WireSocket>();
      var count = 0;
      const consent = VoicePolicy(cloneSelfEnToZh: true, otherSpeakerConsent: true);
      final set = GeminiLiveSet(_profile, voicePolicy: consent,
          directionFilter: DirectionFilter.you,
          open: (url, h) => ++count == 3 ? delayed.future : w.sockets.open(url, h));
      RecognizerConnection? connection;
      unawaited(set.connect(firstSample: 0).then((c) => connection = c));
      a.flushMicrotasks();
      final opening = w.to('zh-Hans');
      expect(_generation(opening).containsKey('speechConfig'), isFalse);
      set.updateVoicePolicy(const VoicePolicy(), DirectionFilter.you);
      expect(opening.closed, isTrue);
      a.flushMicrotasks();
      set.updateVoicePolicy(consent, DirectionFilter.you);
      a.flushMicrotasks();
      w.ack = true;
      set.updateVoicePolicy(const VoicePolicy(), DirectionFilter.you);
      final lateSocket = FakeSocket(Uri.parse('wss://fixture.invalid'), {});
      delayed.complete(lateSocket);
      a.flushMicrotasks();
      expect(connection, isA<InterleavedRecognizerConnection>());
      expect((lateSocket.closed, lateSocket.sentJson.isEmpty), (true, true));
      for (final s in w.sockets.opened.skip(1)) { expect(_generation(s)['speechConfig'], _kore); }
      unawaited(set.close());
    });
  });

  test('auth, billing and location refusals are typed and every failure path redacts the whole profile', () {
    final secrets = [for (final s in _profile.secretValues) ...[s.trim(), Uri.encodeQueryComponent(s.trim())]];
    final details = secrets.join(' ');
    for (final kind in ['401', '403', 'UNAUTHENTICATED', 'PERMISSION_DENIED', 'API_KEY_INVALID',
        'RESOURCE_EXHAUSTED', 'location-json', 'location-close', 'transient', 'dial']) {
      for (final setup in [true, false]) {
        if (!setup && kind == 'dial') continue;
        fakeAsync((a) {
          final wire = _Google(ack: !setup), set = wire.set();
          if (kind == 'dial') {
            wire.sockets.failWhere = (_) => true;
            wire.sockets.failText = details;
          }
          Object? setupError;
          final closed = <ConnectionClosed>[];
          unawaited(set.connect(firstSample: 0).then<void>((c) {
            c.events.where((e) => e is ConnectionClosed).cast<ConnectionClosed>().listen(closed.add);
          }, onError: (Object e) { setupError = e; }));
          a.flushMicrotasks();
          if (kind != 'dial') {
            final s = wire.sockets.last;
            if (kind == 'location-close') {
              s.drop(code: 1008, reason: 'User LOCATION IS NOT SUPPORTED $details');
            } else {
              s.serve({'error': {'code': int.tryParse(kind) ?? (kind == 'transient' ? 503 : 400),
                'status': kind, 'message': '${kind == 'location-json' ? 'Location is not supported' : ''} $details'}});
            }
          }
          a.flushMicrotasks();
          final err = setup ? setupError : closed.single.refusal;
          if (kind == 'transient' || kind == 'dial') {
            expect(err, setup ? isA<ProviderError>() : isNull);
          } else {
            expect(err, isA<Refusal>());
            if (kind.startsWith('location')) expect('$err', contains(_location));
            if (kind == 'location-json') expect('$err', _location);
            if (kind == 'location-close') expect('$err', contains('1008'));
          }
          final description = setup ? '$setupError' : closed.single.reason;
          for (final secret in secrets) {
            expect('$description $err ${jsonEncode(set.setup)}', isNot(contains(secret)), reason: kind);
          }
          expect(wire.sockets.opened.every((s) => s.closed), isTrue);
          unawaited(set.close());
        });
      }
    }
  });

  test('errors outside a socket also redact bare URL-encoded profile values', () {
    final c = AppController(paths: _fixtures(), windows: true);
    expect(c.saveKeys((store) => store.saveProfile(geminiApiKey: 'f+g/x', workspaceId: 'room/a b')), isNull);
    expect(c.redact('f+g/x f%2Bg%2Fx room/a b room%2Fa+b'), '[REDACTED] [REDACTED] [REDACTED] [REDACTED]');
    c.dispose();
  });

  test('early audio never truncates hearing; bilingual turns save filtered 24 kHz PCM and check figures', () {
    fakeAsync((a) {
      final c = _Conversation(a);
      for (final s in [c.en, c.zh]) {
        _heard(s, 'Pay ', lang: 'en');
        _audio(s, [0, 0, 0, 0]);
        _audio(s, [1]);
        _audio(s, [2, 3]);
        _audio(s, [4]);
        _audio(s, [0, 0, 0, 0]);
        _output(s, '请付');
      }
      c.tick(100);
      expect(c.sentences, isEmpty);
      expect(c.session.book.partial?.text, 'Pay');
      for (final s in [c.en, c.zh]) {
        _heard(s, '15 yuan.', finished: true);
        _content(s, {'modelTurn': {'parts': [{'text': '50元。'}]}});
        _audio(s, [5, 6]);
        _audio(s, [0, 0]);
        _complete(s);
      }
      c.tick(200);
      final en = c.sentences.single;
      expect((en.heard, en.translation, en.lang, en.figures?.differ), ('Pay 15 yuan.', '请付50元。', Lang.en, true));
      expect(en.state, SentenceState.played);
      final clip = c.journal.clips['${en.id}_voice']!;
      expect(clip.$1, 24000);
      expect(clip.$2, [1, 2, 3, 4, 0, 0, 0, 0, 5, 6]);
      for (final s in [c.en, c.zh]) {
        _heard(s, '[zh-Already zh-Hans> 明天', lang: 'zh-Hans');
        _heard(s, '[zh-Already zh-Hans> 几点见？');
        _output(s, 'What time tomorrow?');
        _audio(s, [23, 0]);
        _complete(s);
      }
      c.tick(200);
      final zh = c.sentences.last;
      expect(c.sentences, hasLength(2));
      expect((zh.lang, zh.heard, zh.translation), (Lang.zh, '明天几点见？', 'What time tomorrow?'));
      expect(c.journal.clips['${zh.id}_voice']!.$2, [23, 0]);
      c.stop();
    });
  });

  test('idle close measures inactivity, caps internal silence at five seconds and drops its trailing tail', () {
    fakeAsync((a) {
      final c = _Conversation(a);
      _heard(c.en, 'One moment');
      c.tick(1999);
      _output(c.en, '稍');
      c.tick(1999);
      _content(c.en, {'modelTurn': {'parts': [{'text': '等'}]}});
      c.tick(1999);
      _audio(c.en, [1]);
      c.tick(2);
      expect((c.sentences.single.heard, c.sentences.single.translation), ('One moment', null));
      _audio(c.en, [0]);
      _audio(c.en, Uint8List(240010));
      c.tick(1999);
      _audio(c.en, [2, 0]);
      c.tick(1750);
      _audio(c.en, Uint8List(48000));
      c.tick(249);
      expect(c.sentences.single.translation, isNull);
      c.tick(1);
      expect(c.sentences.single.translation, '稍等');
      c.tick(5500);
      final clip = c.journal.clips['${c.sentences.single.id}_voice']!.$2;
      expect(clip.length, 240004);
      expect(clip.first, 1);
      expect(clip.skip(2).take(240000).every((b) => b == 0), isTrue);
      expect(clip.sublist(240002), [2, 0]);
      _complete(c.en);
      c.tick();
      expect(c.sentences, hasLength(1));
      c.stop();
    });
  });

  test('a finished transcription can repeat its prefix, including the final translation', () {
    fakeAsync((a) {
      final c = _Conversation(a);
      _heard(c.en, 'Pay 15');
      _audio(c.en, [1, 2]);
      _heard(c.en, 'PAY  15 yuan.', finished: true);
      _output(c.en, '请付15');
      _content(c.en, {'outputTranscription': {'text': '请付15元。', 'finished': true}});
      _complete(c.en);
      c.tick(250);
      final s = c.sentences.single;
      expect((s.heard, s.translation, s.figures?.differ), ('PAY  15 yuan.', '请付15元。', false));
      c.stop();
    });
  });

  for (final wait in [2500, 5500]) {
    test('a reply starting after ${wait}ms keeps its text and voice on the original card', () {
      fakeAsync((a) {
        final c = _Conversation(a);
        _heard(c.en, 'Ready?', finished: true);
        c.tick(wait);
        _reply(c.en, '准备好了吗', 1);
        c.tick(500);
        _heard(c.en, "Let's go", finished: true);
        _reply(c.en, '走吧', 2);
        c.tick(200);
        expect(c.sentences.map((s) => (s.heard, s.translation)), [('Ready?', '准备好了吗'), ("Let's go", '走吧')]);
        expect(c.journal.clips['s1_voice']?.$2, [1, 0]);
        expect(c.journal.clips['s2_voice']?.$2, [2, 0]);
        c.stop();
      });
    });
  }

  test('fast finished hearings publish immediately while a slow first reply keeps FIFO text and audio', () {
    fakeAsync((a) {
      final c = _Conversation(a);
      _heard(c.en, 'Ready?', finished: true);
      c.tick(1000);
      _heard(c.en, 'Yes', finished: true);
      c.tick();
      expect(c.sentences.map((s) => s.heard), ['Ready?', 'Yes']);
      c.tick(1500);
      _output(c.en, '准备好了吗');
      _audio(c.en, [1, 0]);
      _complete(c.en);
      _output(c.en, '对！');
      _content(c.en, {'outputTranscription': {'text': '对。', 'finished': true}});
      _audio(c.en, [2, 0]);
      _complete(c.en);
      c.tick(200);
      expect(c.sentences.map((s) => s.translation), ['准备好了吗', '对。']);
      expect(c.journal.clips['s1_voice']?.$2, [1, 0]);
      expect(c.journal.clips['s2_voice']?.$2, [2, 0]);
      c.stop();
    });
  });

  test('output after the eight-second reply timeout is discarded before the next hearing', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(1, 3072);
      _heard(c.en, 'Ready?', finished: true);
      c.tick(9000);
      expect(c.sentences.single.state, SentenceState.notTranslated);
      _reply(c.en, '准备好了吗', 3);
      c.tick(420);
      expect(c.journal.record.traces.where((t) => t['reason'] == 'late_reply_dropped'), hasLength(1));
      mic.frames(1, 256); // A soft onset at 9.5 s leaves the late reply distinguishable only by the protocol.
      _heard(c.en, "Let's go", finished: true);
      _reply(c.en, '走吧', 4);
      c.tick(200);
      expect(c.sentences.map((s) => (s.heard, s.translation)), [('Ready?', null), ("Let's go", '走吧')]);
      expect(c.journal.clips['s1_voice'], isNull);
      expect(c.journal.clips['s2_voice']?.$2, [4, 0]);
      c.stop();
    });
  });

  test('a queued hearing has its own eight seconds even while the earlier reply is missing', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(1, 3200);
      _heard(c.en, 'First', finished: true);
      c.tick(4000);
      mic.frames(1, 3200);
      _heard(c.en, 'Next', finished: true);
      c.tick(8001);
      _output(c.en, '迟到');
      _audio(c.en, [7, 0]);
      _complete(c.en);
      c.tick(100);
      expect(c.journal.record.traces.where((t) => t['reason'] == 'late_reply_dropped'), hasLength(1));
      expect(c.sentences.map((s) => s.translation), [null, null]);
      expect(c.journal.clips, isEmpty);
      mic.frames(1, 3200);
      _heard(c.en, 'Hello', finished: true);
      _reply(c.en, '你好', 8);
      c.tick(200);
      expect(c.sentences.last.translation, '你好');
      expect(c.journal.clips['s3_voice']?.$2, [8, 0]);
      c.stop();
    });
  });

  test('an expired response cannot send its remaining PCM or turnComplete to a new transcript', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(1, 3000);
      _heard(c.en, 'First', finished: true);
      c.tick(8100);
      _output(c.en, '迟到');
      c.tick();
      mic.frames(1, 4000);
      _heard(c.en, 'Next', finished: true);
      _audio(c.en, [3, 0]);
      _complete(c.en);
      _reply(c.en, '下一个', 4);
      c.tick(200);
      expect(c.sentences.map((s) => s.translation), [null, '下一个']);
      expect(c.journal.clips['s2_voice']?.$2, [4, 0]);
      expect(c.journal.traces('ignored').where((e) => e['reason'] == 'late_reply_dropped'), hasLength(1));
      c.stop();
    });
  });

  test('fresh captured speech can receive its output first after an unanswered hearing', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(2, 3000);
      _heard(c.en, 'First', finished: true);
      c.tick(8100);
      mic.frames(6, 0);
      mic.frames(3, 4000);
      _reply(c.en, '下一个', 4);
      c.tick(100);
      _heard(c.en, 'Next', finished: true);
      c.tick(200);
      expect(c.sentences.map((s) => (s.heard, s.translation)), [('First', null), ('Next', '下一个')]);
      expect(c.journal.clips['s2_voice']?.$2, [4, 0]);
      c.stop();
    });
  });

  test('a late cumulative input confirmation keeps a settled hearing and its reply on one card', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(3, 3000);
      _heard(c.en, 'Ready');
      c.tick(2000);
      expect(c.sentences.single.heard, 'Ready');
      _heard(c.en, 'Ready?', finished: true);
      _reply(c.en, '准备好了吗', 5);
      c.tick(200);
      expect((c.sentences.single.heard, c.sentences.single.translation), ('Ready?', '准备好了吗'));
      expect(c.journal.clips['s1_voice']?.$2, [5, 0]);
      c.stop();
    });
  });

  test('Gemini keeps both replies aligned when a finished input suffix arrives 500 ms later', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(3, 3000);
      _heard(c.en, 'Meet me');
      c.tick(500);
      expect(c.sentences, isEmpty);
      _heard(c.en, ' at the station.', finished: true);
      _output(c.en, '在车站见我');
      _complete(c.en);
      c.tick();
      mic.frames(2, 3500);
      _heard(c.en, 'Where are you?', finished: true);
      _output(c.en, '你在哪里？');
      _complete(c.en);
      c.tick(8100);
      expect(c.sentences.map((s) => (s.heard, s.translation)), [
        ('Meet me at the station.', '在车站见我'), ('Where are you?', '你在哪里？'),
      ]);
      expect(c.sentences.every((s) => s.state == SentenceState.textOnly), isTrue);
      c.stop();
    });
  });

  for (final (audioFirst, completeFirst) in [(false, false), (true, false), (false, true), (true, true)]) {
    final name = completeFirst ? 'a suffix after turnComplete revises the same sentence' :
        'the first reply chunk settles input once and its late suffix revises the same sentence';
    test('$name, audio=$audioFirst', () {
      fakeAsync((a) {
        final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
        mic.frames(3, 3000);
        _heard(c.en, 'Meet me');
        _audio(c.en, [0, 0]);
        c.tick(500);
        expect(c.sentences, isEmpty);
        if (audioFirst) { _audio(c.en, [5, 0]); } else { _output(c.en, '在车站'); }
        c.tick(150);
        if (audioFirst) { _output(c.en, '在车站'); } else { _audio(c.en, [5, 0]); }
        c.tick(100);
        expect(c.sentences.single.heard, 'Meet me');
        expect(c.sentences.single.firstAudioMs, isNotNull);
        _output(c.en, '见我');
        if (completeFirst) _complete(c.en);
        _heard(c.en, ' at the station.', finished: true);
        if (!completeFirst) _complete(c.en);
        c.tick(100);
        expect((c.sentences.single.heard, c.sentences.single.translation), ('Meet me at the station.', '在车站见我'));
        expect(c.journal.rows.where((r) => r['heard_revised'] == true).single['id'], 's1');
        expect(c.journal.clips['s1_voice']?.$2, [5, 0]);
        mic.frames(2, 3000);
        _heard(c.en, 'Where are you?', finished: true);
        _reply(c.en, '你在哪里？', 7);
        c.tick(8100);
        expect(c.session.book.turns.map((t) => t.heard), ['Meet me at the station.', 'Where are you?']);
        expect(c.sentences.map((s) => (s.heard, s.translation)), [
          ('Meet me at the station.', '在车站见我'), ('Where are you?', '你在哪里？'),
        ]);
        expect(c.journal.clips['s2_voice']?.$2, [7, 0]);
        c.stop();
      });
    });
  }

  test('unfinished and finished suffixes after the 250 ms settle revise the same hearing', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(3, 3000);
      _heard(c.en, 'Meet me');
      _output(c.en, '在车站');
      c.tick(300);
      expect(c.sentences.single.heard, 'Meet me');
      _heard(c.en, ' at the');
      c.tick();
      expect(c.sentences.single.heard, 'Meet me at the');
      _heard(c.en, ' station.', finished: true);
      _output(c.en, '见我');
      _complete(c.en);
      mic.frames(2, 3500);
      _heard(c.en, 'Where are you?', finished: true);
      _output(c.en, '你在哪里？');
      _complete(c.en);
      c.tick();
      expect(c.sentences.map((s) => (s.heard, s.translation, s.state)), [
        ('Meet me at the station.', '在车站见我', SentenceState.textOnly),
        ('Where are you?', '你在哪里？', SentenceState.textOnly),
      ]);
      c.tick(8100);
      expect(c.sentences, hasLength(2));
      expect(c.sentences.any((s) => s.reason?.contains('timeout') == true), isFalse);
      expect(c.journal.rows.where((r) => r['heard_revised'] == true).map((r) => (r['id'], r['heard_text'])),
          [('s1', 'Meet me at the'), ('s1', 'Meet me at the station.')]);
      c.stop();
    });
  });

  for (final fresh in [false, true]) {
    for (final (prefix, suffix, reply) in [
      ('See you at 3 p.m.', ' tomorrow.', '明天下午3点见。'),
      ('See you at 9 a.m.', ' tomorrow morning.', '明天上午9点见。'),
      ('See you at 3 p.m.', ', as planned.', '按计划下午3点见。'),
      ('It costs', ' 300 yuan.', '价格是300元。'),
      ('Meet me in', ' Boston.', '在波士顿见我。'),
      ('Meet me in', ' New York.', '在纽约见我。'),
      ('Meet me in', ' San Francisco.', '在旧金山见我。'),
      ('Meet me in', ' New York City!', '在纽约市见我！'),
      ('Ready', '?', '准备好了吗？'),
    ]) {
      test('English suffix "$suffix" after turnComplete keeps both replies aligned, fresh=$fresh', () {
        fakeAsync((a) {
          final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
          mic.frames(3, 3000);
          _heard(c.en, prefix);
          _reply(c.en, reply, 5);
          c.tick();
          if (fresh) mic.frames(1, 4000);
          _heard(c.en, suffix, finished: true);
          c.tick();
          expect(c.sentences.single.endSample, fresh && suffix != '?' ? 5120 : 3840);
          mic.frames(2, 5000);
          _heard(c.en, 'Where are you?', finished: true);
          _reply(c.en, '你在哪里？', 7);
          c.tick(200);
          expect(c.session.book.turns.map((t) => t.heard), ['$prefix$suffix', 'Where are you?']);
          expect(c.sentences.map((s) => (s.heard, s.translation)), [
            ('$prefix$suffix', reply), ('Where are you?', '你在哪里？'),
          ]);
          expect(c.journal.clips['s1_voice']?.$2, [5, 0]);
          expect(c.journal.clips['s2_voice']?.$2, [7, 0]);
          c.stop();
        });
      });
    }

    test('a new English question after turnComplete stays separate, fresh=$fresh', () {
      fakeAsync((a) {
        final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
        mic.frames(3, 3000);
        _heard(c.en, 'Meet me');
        _output(c.en, '见我');
        c.tick(300);
        _complete(c.en);
        mic.frames(1, fresh ? 4000 : 0);
        _heard(c.en, fresh ? ' Where are you?' : 'Where are you?', finished: true);
        _output(c.en, '你在哪里？');
        _complete(c.en);
        c.tick();
        expect(c.sentences.map((s) => (s.heard, s.translation)), [
          ('Meet me', '见我'), ('Where are you?', '你在哪里？'),
        ]);
        c.stop();
      });
    });
  }

  for (final (prefix, first, rest, reply) in [
    ('Meet me in', ' Boston', ' tomorrow.', '明天在波士顿见我。'),
    ('I think', ' I', ' agree.', '我想我同意。'),
    ('See you', ' Monday?', '', '星期一见吗？'),
    ('Meet Dr.', ' Wang tomorrow.', '', '明天见王医生。'),
  ]) {
    for (final (pause, completeFirst, end) in [(0, false, 8960), (0, true, 8960), (15, false, 18560)]) {
      test('"$first" continues "$prefix" after ${pause * 40} ms of quiet, turnComplete first=$completeFirst', () {
        fakeAsync((a) {
          final mic = _FrameMic(a, frameMs: 40), c = _Conversation(a, mic: mic);
          mic.frames(6, 3000);
          _heard(c.en, prefix);
          _output(c.en, reply);
          mic.frames(pause, 0);
          mic.frames(8, 4000); // 320 ms of speech before turnComplete, crossing the 250 ms settle.
          expect(c.sentences.single.heard, prefix);
          if (completeFirst) _complete(c.en);
          _heard(c.en, first, finished: rest.isEmpty);
          if (rest.isNotEmpty) _heard(c.en, rest, finished: true);
          if (!completeFirst) _complete(c.en);
          c.tick();
          expect(c.session.book.turns.single.heard, '$prefix$first$rest');
          expect(c.session.link.confirmed, end);
          mic.frames(4, 5000);
          _heard(c.en, 'Where are you?', finished: true);
          _reply(c.en, '你在哪里？', 7);
          c.tick(200);
          expect(c.session.book.turns, hasLength(2));
          expect(c.sentences.map((s) => (s.heard, s.translation, s.startSample, s.endSample)), [
            ('$prefix$first$rest', reply, 0, end), ('Where are you?', '你在哪里？', end, end + 2560),
          ]);
          expect(c.journal.clips['s2_voice']?.$2, [7, 0]);
          c.stop();
        });
      });
    }
  }

  test('a name after Mr. stays on the same card inside the 250 ms settle', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(3, 3000);
      _heard(c.en, 'Meet Mr.');
      _output(c.en, '明天见王先生。');
      mic.frames(2, 4000);
      _heard(c.en, ' Wang tomorrow.', finished: true);
      _complete(c.en);
      c.tick();
      final sentence = c.sentences.single;
      expect((sentence.heard, sentence.translation, sentence.endSample), ('Meet Mr. Wang tomorrow.', '明天见王先生。', 6400));
      c.stop();
    });
  });

  test('an 800 ms pause before " Where" starts a new question even while the reply is streaming', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(3, 3000);
      _heard(c.en, 'Meet me');
      _output(c.en, '见我');
      mic.frames(10, 0);
      mic.frames(2, 4000);
      _heard(c.en, ' Where');
      _heard(c.en, ' are you?', finished: true);
      _complete(c.en);
      _reply(c.en, '你在哪里？', 7);
      c.tick(200);
      expect(c.session.book.turns, hasLength(2));
      expect(c.sentences.map((s) => (s.heard, s.translation, s.startSample, s.endSample)), [
        ('Meet me', '见我', 0, 3840), ('Where are you?', '你在哪里？', 16640, 19200),
      ]);
      c.stop();
    });
  });

  test('speech continuing through reply settling keeps tomorrow after p.m. on the same card', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(3, 3000);
      _heard(c.en, 'See you at 3 p.m.');
      _output(c.en, '明天下午3点见。');
      _audio(c.en, [5, 0]);
      mic.frames(4, 4000);
      expect(c.sentences.single.endSample, 3840);
      _heard(c.en, ' tomorrow.', finished: true);
      _complete(c.en);
      mic.frames(2, 5000);
      _heard(c.en, 'Where are you?', finished: true);
      _reply(c.en, '你在哪里？', 7);
      c.tick(200);
      expect(c.session.book.turns, hasLength(2));
      expect(c.sentences.map((s) => (s.heard, s.translation, s.startSample, s.endSample)), [
        ('See you at 3 p.m. tomorrow.', '明天下午3点见。', 0, 8960), ('Where are you?', '你在哪里？', 8960, 11520),
      ]);
      expect(c.journal.clips['s1_voice']?.$2, [5, 0]);
      expect(c.journal.clips['s2_voice']?.$2, [7, 0]);
      c.stop();
    });
  });

  for (final (prefix, first, rest, reply) in [
    ('Meet me', ' Where', ' are you?', '你在哪里？'),
    ('Meet me', " I'm", ' here.', '我在这里。'),
    ('Meet me', ' Where?', '', '哪里？'),
    ('Meet me.', ' Boston.', '', '波士顿。'),
    ('Meet me.', ' 300 yuan.', '', '300元。'),
    ('Meet me on Main St.', ' Thanks.', '', '谢谢。'),
    ('Meet me with Smith Jr.', ' Thanks.', '', '谢谢。'),
    ('Meet me with Smith Sr.', ' Thanks.', '', '谢谢。'),
  ]) {
    test('fresh "$first" after "$prefix" starts a new English card', () {
      fakeAsync((a) {
        final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
        mic.frames(3, 3000);
        _heard(c.en, prefix);
        _reply(c.en, '见我', 5);
        c.tick();
        mic.frames(2, 4000);
        _heard(c.en, first, finished: rest.isEmpty);
        if (rest.isNotEmpty) _heard(c.en, rest, finished: true);
        _reply(c.en, reply, 7);
        c.tick(200);
        expect(c.session.book.turns.map((t) => t.heard), [prefix, first.trimLeft() + rest]);
        expect(c.sentences.map((s) => (s.translation, s.startSample, s.endSample)), [
          ('见我', 0, 3840), (reply, 3840, 6400),
        ]);
        expect(c.journal.clips['s2_voice']?.$2, [7, 0]);
        c.stop();
      });
    });
  }

  for (final (delay, expired) in [(449, false), (450, true)]) {
    test('a cumulative final arrives ${delay}ms after turnComplete, expired=$expired', () {
      fakeAsync((a) {
        final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
        mic.frames(3, 3000);
        _heard(c.en, 'Meet me');
        _reply(c.en, '见我', 5);
        c.tick();
        mic.buffered(1280, 0); // Move the recording forward without advancing the timer.
        c.tick(delay);
        _heard(c.en, 'Meet me here.', finished: true);
        if (expired) _reply(c.en, '在这里见我。', 7);
        c.tick(200);
        expect(c.sentences.map((s) => (s.heard, s.translation)), expired
            ? [('Meet me', '见我'), ('Meet me here.', '在这里见我。')]
            : [('Meet me here.', '见我')]);
        c.stop();
      });
    });
  }

  for (final (lang, settled) in [(Lang.zh, false), (Lang.zh, true), (Lang.en, true)]) {
    test('a finished repeat of a punctuated $lang question confirms its only card, settled=$settled', () {
      fakeAsync((a) {
        final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
        final english = lang == Lang.en, socket = english ? c.en : c.zh;
        final question = english ? 'Ready?' : '准备好了吗？', reply = english ? '准备好了吗？' : 'Ready?';
        mic.frames(3, 3000);
        _heard(socket, question);
        _output(socket, reply);
        _audio(socket, [5, 0]);
        if (settled) {
          c.tick(300);
          expect(c.sentences.single.heard, question);
        } else {
          mic.frames(1, 4000);
          expect(c.sentences, isEmpty);
        }
        if (english) _complete(socket);
        _heard(socket, question, finished: true);
        if (!english) _complete(socket);
        c.tick(200);
        expect((c.sentences.single.heard, c.sentences.single.translation), (question, reply));
        expect(c.session.book.totalTurns, 1);
        expect(c.journal.clips['s1_voice']?.$2, [5, 0]);
        c.stop();
      });
    });
  }

  for (final audioFirst in [false, true]) {
    test('a new streaming reply ends the previous suffix window, audioFirst=$audioFirst', () {
      fakeAsync((a) {
        final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
        mic.frames(3, 3000);
        _heard(c.en, 'Meet me');
        _reply(c.en, '见我', 5);
        c.tick();
        mic.frames(2, 4000);
        if (audioFirst) { _audio(c.en, [7, 0]); } else { _output(c.en, '在这里。'); }
        _heard(c.en, ' here.', finished: true);
        if (audioFirst) { _output(c.en, '在这里。'); } else { _audio(c.en, [7, 0]); }
        _complete(c.en);
        c.tick(200);
        expect(c.session.book.turns.map((t) => t.heard), ['Meet me', 'here.']);
        expect(c.sentences.map((s) => (s.heard, s.translation, s.startSample, s.endSample)), [
          ('Meet me', '见我', 0, 3840), ('here.', '在这里。', 3840, 6400),
        ]);
        expect(c.journal.clips['s1_voice']?.$2, [5, 0]);
        expect(c.journal.clips['s2_voice']?.$2, [7, 0]);
        c.stop();
      });
    });
  }

  for (final (resumed, delay) in [(false, 0), (true, 0), (false, 300)]) {
    test('two Mandarin chunks ${delay}ms apart after turnComplete revise one card, resumed=$resumed', () {
      fakeAsync((a) {
        final mic = _FrameMic(a, frameMs: 40), c = _Conversation(a, mic: mic);
        mic.frames(5, 3000);
        _heard(c.zh, '请帮我');
        _output(c.zh, 'Please help me book a flight for tomorrow.');
        if (resumed) {
          mic.frames(12, 0);
          mic.frames(5, 4000);
        }
        _complete(c.zh);
        c.tick(delay);
        _heard(c.zh, '订明天的');
        c.tick(delay);
        expect(c.sentences.single.heard, '请帮我订明天的');
        _heard(c.zh, '机票。', finished: true);
        c.tick();
        expect(c.session.book.turns.single.heard, '请帮我订明天的机票。');
        expect(c.sentences.single.endSample, resumed ? 14080 : 3200);
        mic.frames(5, 5000);
        _heard(c.zh, '你在哪里？', finished: true);
        _reply(c.zh, 'Where are you?', 7);
        c.tick(200);
        expect(c.sentences.map((s) => (s.heard, s.translation)), [
          ('请帮我订明天的机票。', 'Please help me book a flight for tomorrow.'), ('你在哪里？', 'Where are you?'),
        ]);
        c.stop();
      });
    });
  }

  for (final fresh in [false, true]) {
    test('an unfinished Mandarin repeat or fresh utterance starts a new hearing, fresh=$fresh', () {
      fakeAsync((a) {
        final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
        mic.frames(3, 3000);
        _heard(c.zh, '晚上好');
        _reply(c.zh, 'Good evening', 5);
        mic.frames(1, fresh ? 4000 : 0);
        final next = fresh ? '你在哪里？' : '晚上好';
        final reply = fresh ? 'Where are you?' : 'Good evening again';
        _heard(c.zh, next);
        _reply(c.zh, reply, 7);
        c.tick(200);
        expect(c.sentences.map((s) => (s.heard, s.translation)), [('晚上好', 'Good evening'), (next, reply)]);
        expect(c.journal.clips['s2_voice']?.$2, [7, 0]);
        c.stop();
      });
    });
  }

  for (final (moreVoice, quiet, suffix, end) in [
    (0, 0, true, 3200), (10, 0, true, 9600), (5, 12, true, 14080), (5, 20, false, 3200),
  ]) {
    test('Mandarin after turnComplete respects new speech, voiced=$moreVoice quiet=$quiet', () {
      fakeAsync((a) {
        final mic = _FrameMic(a, frameMs: 40), c = _Conversation(a, mic: mic);
        mic.frames(5, 3000);
        _heard(c.zh, '请帮我');
        _output(c.zh, 'Please help me');
        if (quiet > 0) mic.frames(quiet, 0);
        if (moreVoice > 0) mic.frames(moreVoice, 4000);
        _complete(c.zh);
        if (suffix) {
          _heard(c.zh, '订明天的机票。', finished: true);
          mic.frames(5, 5000);
        }
        _heard(c.zh, '你在哪里？', finished: true);
        _reply(c.zh, 'Where are you?', 7);
        c.tick(200);
        expect(c.sentences.map((s) => (s.heard, s.translation)), [
          (suffix ? '请帮我订明天的机票。' : '请帮我', 'Please help me'), ('你在哪里？', 'Where are you?'),
        ]);
        expect(c.sentences.first.endSample, end);
        c.stop();
      });
    });
  }

  for (final lang in Lang.values) {
    test('two $lang questions keep both cards and replies at 230 ms inside reply settling', () {
      fakeAsync((a) {
        final mic = _FrameMic(a, frameMs: 40), c = _Conversation(a, mic: mic);
        final english = lang == Lang.en, socket = english ? c.en : c.zh;
        final first = english ? 'Ready?' : '准备好了吗？', next = english ? 'Where are you?' : '你在哪里？';
        final reply1 = english ? '准备好了吗？' : 'Ready?', reply2 = english ? '你在哪里？' : 'Where are you?';
        mic.frames(5, 3000);
        _heard(socket, first);
        _output(socket, reply1);
        _audio(socket, [1, 0]);
        if (english) {
          c.tick(150);
          mic.frames(2, 3500); // Just as in a delayed mic callback, no intervening silent frame.
        } else {
          mic.frames(4, 0);
          mic.frames(1, 3500);
          c.tick(30);
        }
        expect(c.sentences, isEmpty);
        _heard(socket, next, finished: true);
        c.tick();
        expect(c.session.book.turns.map((t) => t.heard), [first, next]);
        expect(c.sentences.first.endSample, 3200);
        expect(c.sentences.last.startSample, greaterThanOrEqualTo(3200));
        _complete(socket);
        _reply(socket, reply2, 2);
        c.tick(300);
        expect(c.sentences.map((s) => (s.heard, s.translation)), [(first, reply1), (next, reply2)]);
        expect(c.journal.clips['s1_voice']?.$2, [1, 0]);
        expect(c.journal.clips['s2_voice']?.$2, [2, 0]);
        c.stop();
        expect(c.journal.record.summary.turns, 2);
      });
    });
  }

  test('a lowercase continuation during reply settling stays with the unfinished sentence', () {
    fakeAsync((a) {
      final mic = _FrameMic(a, frameMs: 40), c = _Conversation(a, mic: mic);
      mic.frames(5, 3000);
      _heard(c.en, 'Meet me');
      _output(c.en, '在车站见我');
      mic.frames(4, 0);
      mic.frames(1, 3500);
      _heard(c.en, ' at the');
      _heard(c.en, ' station.', finished: true);
      _complete(c.en);
      c.tick(300);
      expect((c.sentences.single.heard, c.sentences.single.translation), ('Meet me at the station.', '在车站见我'));
      c.stop();
    });
  });

  test('speech captured during reply settling makes the next same-language final a new hearing', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(3, 3000);
      _heard(c.en, 'Ready?');
      _output(c.en, '准备好了吗');
      c.tick(150);
      mic.frames(1, 3500);
      c.tick(20);
      expect(c.sentences.single.heard, 'Ready?');
      _heard(c.en, 'Where are you?', finished: true);
      _complete(c.en);
      _reply(c.en, '你在哪里？', 3);
      c.tick(200);
      expect(c.sentences.map((s) => (s.heard, s.translation)), [('Ready?', '准备好了吗'), ('Where are you?', '你在哪里？')]);
      c.stop();
    });
  });

  test('an opposite-script input starts a hearing while the settled English reply is still open', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(3, 3000);
      _heard(c.en, 'Meet me');
      _output(c.en, '见我');
      c.tick(300);
      mic.frames(1, 0);
      _heard(c.en, '你好', finished: true);
      _complete(c.en);
      c.tick();
      _heard(c.zh, '你好', finished: true);
      _output(c.zh, 'Hello');
      _complete(c.zh);
      c.tick();
      expect(c.sentences.map((s) => (s.heard, s.translation)), [('Meet me', '见我'), ('你好', 'Hello')]);
      c.stop();
    });
  });

  test('a Gemini owner reply 7.52 s after arbitration still binds to the published card', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(4, 3000);
      _heard(c.en, '早上好', finished: true);
      c.tick(1200);
      expect(c.sentences.single.heard, '早上好');
      mic.frames(94, 1); // Keep the mic running quietly past the old 6 s pin, within the 8 s reply deadline.
      _heard(c.zh, '早上好', finished: true);
      _reply(c.zh, 'Good morning', 3);
      c.tick(200);
      expect(c.sentences.single.translation, 'Good morning');
      expect(c.journal.clips['s1_voice']?.$2, [3, 0]);
      c.stop();
    });
  });

  test('a finished target-language hearing publishes without reserving a Google reply', () {
    fakeAsync((a) {
      final c = _Conversation(a);
      _heard(c.en, '你好', finished: true); // This socket targets Mandarin with echoTargetLanguage disabled.
      c.tick(1199);
      expect(c.sentences, isEmpty);
      c.tick(1);
      expect(c.sentences.single.heard, '你好');
      _heard(c.en, 'Ready?', finished: true);
      _reply(c.en, '准备好了吗', 5);
      c.tick(200);
      expect(c.sentences.map((s) => (s.heard, s.translation)), [('你好', null), ('Ready?', '准备好了吗')]);
      expect(c.journal.clips['s2_voice']?.$2, [5, 0]);
      c.stop();
    });
  });

  for (final nextAt in [7900, 8100]) {
    test('an unanswered First cannot take the reply to Next heard at ${nextAt}ms', () {
      fakeAsync((a) {
        final c = _Conversation(a);
        _heard(c.en, 'First', finished: true);
        c.tick(nextAt);
        _heard(c.en, 'Next', finished: true);
        c.tick(8200 - nextAt);
        expect(c.sentences.first.state, SentenceState.notTranslated);
        _reply(c.en, '下一个', 4);
        c.tick(200);
        expect(c.sentences.map((s) => (s.heard, s.translation)), [('First', null), ('Next', '下一个')]);
        expect(c.journal.clips['s2_voice']?.$2, [4, 0]);
        c.stop();
      });
    });
  }

  test('one reply to two hearings 150 ms apart leaves the following Hello free to translate', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(1, 3000);
      _heard(c.en, 'Good morning!', finished: true);
      c.tick(70);
      mic.frames(1, 4000);
      _heard(c.en, 'Next', finished: true);
      _reply(c.en, '早上好', 1);
      c.tick(8000);
      expect(c.sentences.last.state, SentenceState.notTranslated);
      mic.frames(1, 3000);
      _heard(c.en, 'Hello', finished: true);
      _reply(c.en, '你好', 3);
      c.tick(200);
      expect(c.sentences.map((s) => (s.heard, s.translation)), [('Good morning!', '早上好'), ('Next', null),
          ('Hello', '你好')]);
      expect(c.journal.clips['s2_voice'], isNull);
      expect(c.journal.clips['s3_voice']?.$2, [3, 0]);
      c.stop();
    });
  });

  test('audio starts the two-second output idle timer and later output extends it', () {
    fakeAsync((a) {
      final c = _Conversation(a);
      _heard(c.en, 'Ready?', finished: true);
      c.tick(2500);
      _audio(c.en, [11, 0]);
      c.tick(1900);
      _heard(c.en, 'Yes', finished: true);
      _output(c.en, '准备好了');
      c.tick(1900);
      _content(c.en, {'modelTurn': {'parts': [{'text': '吗'}]}});
      c.tick(2000); // No turnComplete for the first reply.
      _reply(c.en, '对', 12);
      c.tick(200);
      expect(c.sentences.map((s) => (s.heard, s.translation)), [('Ready?', '准备好了吗'), ('Yes', '对')]);
      expect(c.journal.clips['s1_voice']?.$2, [11, 0]);
      expect(c.journal.clips['s2_voice']?.$2, [12, 0]);
      c.stop();
    });
  });

  test('unfinished input gets two seconds from its last fragment and then a full eight-second reply window', () {
    fakeAsync((a) {
      final c = _Conversation(a);
      _heard(c.en, 'Ready');
      c.tick(1500);
      _heard(c.en, '?');
      c.tick(1999);
      expect(c.sentences, isEmpty);
      c.tick(1);
      expect(c.sentences.single.heard, 'Ready?');
      c.tick(7999);
      _reply(c.en, '准备好了吗', 9);
      c.tick(100);
      expect(c.sentences.single.translation, '准备好了吗');
      expect(c.journal.clips['s1_voice']?.$2, [9, 0]);
      c.stop();
    });
  });

  test('unfinished speakers 300 ms apart keep their separate transcripts, streaming text and voices', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(4, 3000);
      for (final socket in [c.en, c.zh]) { _heard(socket, 'Which city?'); }
      _output(c.en, '哪个');
      _audio(c.en, [12, 0]);
      c.tick(60);
      mic.frames(2, 0);
      mic.frames(1, 3500);
      for (final socket in [c.en, c.zh]) { _heard(socket, '在波士顿见我。'); }
      _output(c.en, '城市？');
      _output(c.zh, 'Meet me');
      c.tick();
      expect(c.sentences.single.heard, 'Which city?');
      for (var i = 0; i < 3; i++) {
        c.tick(150);
        _audio(c.zh, [21, 0]);
      }
      c.tick();
      expect(c.sentences.map((s) => (s.lang, s.heard)), [(Lang.en, 'Which city?'), (Lang.zh, '在波士顿见我。')]);
      _output(c.zh, ' in Boston.');
      c.tick(2100); // Neither socket receives turnComplete or a finished transcript.
      expect(c.sentences.map((s) => s.translation), ['哪个城市？', 'Meet me in Boston.']);
      expect(c.journal.clips['s1_voice']?.$2, [12, 0]);
      expect(c.journal.clips['s2_voice']?.$2, [21, 0, 21, 0, 21, 0]);
      c.stop();
    });
  });

  test('400 ms of observed silence keeps the unfinished input open until Gemini replies', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(4, 3000);
      _heard(c.en, 'Meet');
      mic.frames(4, 0);
      _heard(c.en, ' at the station');
      mic.frames(1, 0);
      expect(c.sentences, isEmpty);
      _output(c.en, '在车站见');
      c.tick(250);
      expect(c.sentences.single.heard, 'Meet at the station');
      expect(c.sentences.single.endSample, 5120);
      _audio(c.en, [7, 0]);
      _complete(c.en);
      c.tick(100);
      expect(c.sentences.single.translation, '在车站见');
      c.stop();
    });
  });

  test('a mixed-language name inside a sentence stays inline', () {
    fakeAsync((a) {
      final c = _Conversation(a);
      _heard(c.en, 'Please call ');
      _heard(c.en, '王小明');
      _heard(c.en, ' tomorrow morning.', finished: true);
      _reply(c.en, '请明早打电话。', 2);
      c.tick();
      expect(c.sentences.single.heard, 'Please call 王小明 tomorrow morning.');
      c.stop();
    });
  });

  test('a voiced pause separates opposite scripts even without punctuation', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(4, 3000);
      _heard(c.en, 'Which city');
      mic.frames(3, 0);
      mic.frames(1, 3500);
      for (final socket in [c.en, c.zh]) { _heard(socket, '波士顿'); }
      c.tick();
      expect(c.sentences.single.heard, 'Which city');
      c.tick(2000);
      expect(c.sentences.map((s) => (s.heard, s.startSample, s.endSample)),
          [('Which city', 0, 5120), ('波士顿', 6400, 10240)]);
      c.stop();
    });
  });

  test('a second unfinished input stays open when the first queued reply closes', () {
    fakeAsync((a) {
      final c = _Conversation(a);
      _heard(c.en, 'First', finished: true);
      c.tick(300);
      _heard(c.en, 'Next');
      _output(c.en, '第一');
      _audio(c.en, [1, 0]);
      c.tick(500);
      expect(c.sentences.single.heard, 'First');
      _complete(c.en);
      c.tick();
      expect(c.sentences.single.heard, 'First');
      expect(c.session.book.partial?.text, 'Next');
      _reply(c.en, '下一个', 2);
      c.tick(200);
      expect(c.sentences.map((s) => (s.heard, s.translation)), [('First', '第一'), ('Next', '下一个')]);
      c.stop();
    });
  });

  test('the previous reply can finish between Next and its finished suffix without shifting either reply', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(3, 3000);
      _heard(c.en, 'First.', finished: true);
      _output(c.en, '第一');
      mic.frames(2, 3500);
      _heard(c.en, 'Next');
      _complete(c.en);
      c.tick();
      expect(c.sentences.single.heard, 'First.');
      _heard(c.en, ' one.', finished: true);
      _output(c.en, '下一个');
      _complete(c.en);
      mic.frames(2, 4000);
      _heard(c.en, 'Where are you?', finished: true);
      _output(c.en, '你在哪里？');
      _complete(c.en);
      c.tick();
      expect(c.sentences.map((s) => (s.heard, s.translation)), [
        ('First.', '第一'), ('Next one.', '下一个'), ('Where are you?', '你在哪里？'),
      ]);
      c.tick(8100);
      expect(c.sentences, hasLength(3));
      expect(c.sentences.map((s) => s.state), everyElement(SentenceState.textOnly));
      expect(c.sentences.any((s) => s.reason?.contains('timeout') == true), isFalse);
      c.stop();
    });
  });

  test('an owned soft reply uses current frame bounds after an incompatible peer stretch', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(4, 3000);
      _heard(c.en, 'Which city?', finished: true);
      _reply(c.en, '哪个城市？', 1);
      mic.frames(6, 0);
      mic.frames(1, 250);
      _heard(c.zh, '在波士顿见我。', finished: true);
      _reply(c.zh, 'Meet me in Boston.', 2);
      c.tick(200);
      expect(c.sentences.map((s) => (s.startSample, s.endSample)), [(0, 5120), (12800, 14080)]);
      c.stop();
    });
  });

  test('revoking unused voice consent leaves a waiting stock hearing available to the owning socket', () {
    fakeAsync((a) {
      final c = _Conversation(a);
      c.stages.updateVoicePolicy(const VoicePolicy(otherSpeakerConsent: true), DirectionFilter.both);
      _heard(c.en, '早上好', finished: true);
      c.tick(100);
      c.stages.updateVoicePolicy(const VoicePolicy(), DirectionFilter.both);
      expect(c.sentences, isEmpty);
      _heard(c.zh, '早上好', finished: true);
      _reply(c.zh, 'Good morning', 3);
      c.tick(200);
      expect(c.sentences.single.translation, 'Good morning');
      expect(c.journal.clips['s1_voice']?.$2, [3, 0]);
      c.stop();
    });
  });

  test('target-language input cannot take an output-first reply for the next captured utterance', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(4, 3000);
      mic.frames(6, 0);
      mic.frames(3, 4000); // Both utterances are on the recording before the first transcript arrives.
      _heard(c.en, '你好', finished: true);
      c.tick(1200);
      _reply(c.en, '准备好了吗', 9);
      c.tick(100);
      _heard(c.en, 'Ready?', finished: true);
      c.tick(200);
      expect(c.sentences.map((s) => (s.heard, s.translation)), [('你好', null), ('Ready?', '准备好了吗')]);
      expect(c.journal.clips['s2_voice']?.$2, [9, 0]);
      c.stop();
    });
  });

  test('new voiced samples after an output-only turnComplete start a fresh sentence', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(4, 3000);
      _reply(c.en, '准备好了吗', 6);
      mic.frames(6, 0);
      mic.frames(3, 4000);
      _heard(c.en, "Let's go", finished: true);
      _reply(c.en, '走吧', 7);
      c.tick(200);
      final s = c.sentences.single;
      expect((s.heard, s.translation, s.startSample, s.endSample), ("Let's go", '走吧', 10240, 16640));
      expect(c.journal.clips['s1_voice']?.$2, [7, 0]);
      c.stop();
    });
  });

  test('Both sockets report the same recorded speech even when the peer reports well after publication', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(4, 3000);
      _heard(c.en, 'Ready?', finished: true);
      _reply(c.en, '准备好了吗', 8);
      c.tick();
      mic.frames(18, 0);
      _heard(c.zh, '准备好了吗'); // The peer identifies the same audio differently.
      c.tick();
      expect(c.session.book.partial?.startSample, 0);
      _heard(c.zh, '？', finished: true);
      _complete(c.zh);
      c.tick(700);
      final s = c.sentences.single;
      expect((s.heard, s.translation, s.startSample, s.endSample), ('Ready?', '准备好了吗', 0, 5120));
      expect(c.session.book.totalTurns, 1);
      c.stop();
    });
  });

  test('Stop immediately after an idle Both to You switch finishes at the same clock time', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic), old = c.zh;
      mic.frames(1, 0);
      c.stages.updateVoicePolicy(const VoicePolicy(), DirectionFilter.you);
      c.session.setDirectionFilter(DirectionFilter.you);
      unawaited(c.session.stop());
      c.tick();
      expect(old.closed, isTrue);
      expect(c.session.stopped, isTrue);
      expect(c.journal.finished, isTrue);
      unawaited(c.stages.close());
    });
  });

  test('ordinary Stop allows a late final and its translation a full grace period each', () {
    fakeAsync((a) {
      final c = _Conversation(a), en = c.en;
      _heard(en, 'Ready');
      c.tick();
      unawaited(c.session.stop());
      c.tick(1499);
      _heard(en, 'Ready?', finished: true);
      c.tick(1499);
      expect(c.session.stopped, isFalse);
      _output(en, '准备好了吗');
      _complete(en);
      c.tick();
      expect(c.journal.record.sentences.single['translated_text'], '准备好了吗');
      expect(c.session.stopped, isTrue);
      unawaited(c.stages.close());
    });
  });

  for (final stop in [true, false]) {
    test('unfinished words publish immediately on ${stop ? 'Stop' : 'handover'} and keep their reply', () {
      fakeAsync((a) {
        final mic = _FrameMic(a), c = _Conversation(a, mic: mic), en = c.en;
        mic.frames(3, 3000);
        _heard(en, 'Meet me');
        c.tick();
        if (stop) { unawaited(c.session.stop()); } else { en.serve({'goAway': {}}); }
        c.tick();
        expect(c.sentences.single.heard, 'Meet me');
        expect(en.closed, isFalse);
        c.tick(1499);
        _heard(en, ' at the station');
        _output(en, '在车站见我');
        _complete(en);
        c.tick();
        final row = c.journal.record.sentences.single;
        expect((row['heard_text'], row['translated_text']), ('Meet me at the station', '在车站见我'));
        if (stop) {
          expect(c.session.stopped, isTrue);
          unawaited(c.stages.close());
        } else {
          expect(en.closed, isTrue);
          c.stop();
        }
      });
    });
  }

  test('goAway before the first transcript keeps the socket until its recorded speech has a reply', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic), old = c.en;
      mic.frames(3, 3072);
      old.serve({'goAway': {}});
      c.tick();
      expect(c.en, isNot(same(old)));
      expect(old.closed, isFalse);
      expect(old.sentJson.last, {'realtimeInput': {'audioStreamEnd': true}});
      mic.frames(2, 4096); // The old socket's capture ended before these frames.
      _heard(old, 'Good morning!', finished: true);
      c.tick();
      expect(old.closed, isFalse);
      final s = c.sentences.single;
      expect((s.heard, s.startSample, s.endSample), ('Good morning!', 0, 3840));
      _reply(old, '早上好', 8);
      c.tick(200);
      expect(s.translation, '早上好');
      expect(c.journal.clips['s1_voice']?.$2, [8, 0]);
      expect(old.closed, isTrue);
      c.stop();
    });
  });

  test('both Gemini candidates keep the first sample span even with a second utterance already recorded', () {
    fakeAsync((a) {
      final wire = _Google(), mic = GeminiMicTimeline(0), bridge = SpeechToSpeechBridge();
      final sockets = <RecognizerConnection>[], spans = <(Lang, int, int)>[];
      for (final source in Lang.values) {
        unawaited(GeminiLiveSocket.connect(_profile, sourceLang: source, bridge: bridge,
            firstSample: 0, copyVoice: false,
            microphone: mic, open: wire.sockets.open, onOpening: (s) {
          sockets.add(s);
          s.events.where((e) => e is FinalSentence).cast<FinalSentence>().listen((e) {
            spans.add((source, e.startSample, e.endSample));
          });
        }));
      }
      a.flushMicrotasks();
      var position = 0;
      void samples(int count, int level) {
        final pcm = Int16List(count)..fillRange(0, count, level);
        final frame = MicFrame(pcm.buffer.asUint8List(), position);
        for (final socket in sockets) { socket.send(frame); }
        position += count;
      }
      samples(5120, 3000);
      _heard(wire.to('zh-Hans'), 'Ready?', finished: true);
      _reply(wire.to('zh-Hans'), '准备好了吗', 1);
      a.flushMicrotasks();
      samples(7680, 0);
      samples(3840, 4000);
      _heard(wire.to('en'), 'Are you ready?', finished: true);
      _heard(wire.to('en'), '你好', finished: true);
      a.flushMicrotasks();
      expect(spans, [(Lang.en, 0, 5120), (Lang.zh, 0, 5120), (Lang.zh, 10240, 16640)]);
      for (final socket in sockets) { unawaited(socket.close()); }
      a.flushMicrotasks();
      expect(a.pendingTimers, isEmpty);
    });
  });

  test('a hearing after turnComplete recovers its already finished text and voice exactly once', () {
    fakeAsync((a) {
      final c = _Conversation(a);
      _output(c.en, '早上好');
      _audio(c.en, [31, 0]);
      _complete(c.en);
      c.tick(50);
      _heard(c.en, 'Good');
      _output(c.en, '下一个'); // Output for the next turn begins before the late first hearing finishes.
      _audio(c.en, [32, 0]);
      _heard(c.en, ' morning!', finished: true);
      c.tick(100);
      _heard(c.en, 'Next', finished: true);
      _complete(c.en);
      c.tick(200);
      expect(c.sentences.map((s) => (s.heard, s.translation)), [('Good morning!', '早上好'), ('Next', '下一个')]);
      expect(c.journal.clips['s1_voice']?.$2, [31, 0]);
      expect(c.journal.clips['s2_voice']?.$2, [32, 0]);
      c.stop();
      expect(a.pendingTimers, isEmpty);
    });
  });

  test('late input after an output-only reply gets 450 ms of quiet from the last fragment', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(3, 3000);
      _output(c.en, '在车站见我');
      _complete(c.en);
      _heard(c.en, 'Meet me');
      c.tick(350);
      expect(c.sentences, isEmpty);
      _heard(c.en, ' at the station.');
      c.tick(449);
      expect(c.sentences, isEmpty);
      c.tick(1);
      expect((c.sentences.single.heard, c.sentences.single.translation), ('Meet me at the station.', '在车站见我'));
      c.stop();
    });
  });

  test('Gemini rescues a crossed language decision with the matching output direction', () {
    fakeAsync((a) {
      final c = _Conversation(a);
      _heard(c.en, '你好朋友', lang: 'zh', finished: true);
      _output(c.en, '这是中文');
      _complete(c.en);
      c.tick(20);
      _heard(c.zh, 'Hi', finished: true);
      _output(c.zh, 'Hello friend');
      _audio(c.zh, [11, 0]);
      _complete(c.zh);
      c.tick(100);
      final s = c.sentences.single;
      expect((s.lang, s.heard, s.translation), (Lang.zh, '你好朋友', 'Hello friend'));
      expect(c.journal.clips['s1_voice']?.$2, [11, 0]);
      c.stop();
    });
  });

  test('a delayed off-pair reply binds to the translating socket once and skips EN/ZH figures', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(4, 3000);
      for (final socket in [c.zh, c.en]) { _heard(socket, '열두 개 12', lang: 'ko', finished: true); }
      _complete(c.zh); // The silent socket can finish before the peer has even sent its first text.
      c.tick(500);
      _reply(c.en, '三十个', 5);
      c.tick(500);
      final s = c.sentences.single;
      expect([s.lang, s.translation, s.detectedLang, s.figures, s.hasFigures],
          [Lang.en, '三十个', 'off_pair', null, false]);
      c.stop();
      final row = c.journal.record.sentences.single;
      expect(row['translated_text'], '三十个');
      expect(figureMark(row), isNull);
    });
  });

  test('interruption, text-only, off-pair and goAway finish cleanly; a fresh pair hears the next turn', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(1, 0);
      _heard(c.en, 'First question');
      _output(c.en, '第一个问题');
      _content(c.en, {'interrupted': true});
      c.tick(300);
      expect((c.sentences.single.translation, c.sentences.single.state), ('第一个问题', SentenceState.textOnly));
      mic.frames(1, 0);
      _heard(c.zh, 'ภาษาไทย 12', lang: 'th');
      _output(c.zh, 'Thai 30');
      _complete(c.zh);
      c.tick(350);
      final thai = c.sentences.last;
      expect((thai.detectedLang, thai.translation, thai.figures, thai.hasFigures),
          ('off_pair', 'Thai 30', null, false));
      final row = c.journal.record.sentences.last;
      expect([row['decision'], row['detected_lang'], row['translated_text'], figureMark(row)],
          ['gemini_off_pair', 'off_pair', 'Thai 30', null]);
      final oldEn = c.en, oldZh = c.zh;
      c.en.serve({'goAway': {'timeLeft': '1s'}});
      c.tick();
      expect(c.session.reconnects, 0);
      expect((oldEn.closed, oldZh.closed, c.zh), (true, false, oldZh));
      expect(c.wire.sockets.opened, hasLength(3));
      expect(c.en.sentJson[1], _packet(Uint8List(32000)));
      c.tick(200);
      mic.frames(1, 3000);
      _heard(c.zh, '你好');
      _output(c.zh, 'Hello');
      _complete(c.zh);
      c.tick(2000);
      expect(c.sentences.last.translation, 'Hello');
      expect(c.sentences.last.state, SentenceState.textOnly);
      expect(c.session.inFlight, 0);
      c.stop();
    });
  });

  test('echo and filtered turns never deliver their buffered reply to a later identical hearing', () {
    fakeAsync((a) {
      final c = _Conversation(a);
      _heard(c.en, 'Good morning');
      _output(c.en, '大家早上好');
      _audio(c.en, Uint8List(24000)..[0] = 7);
      _complete(c.en);
      c.tick(300);
      _heard(c.zh, '大家早上好');
      _output(c.zh, 'Echo');
      _complete(c.zh);
      c.tick(1200);
      c.session.setDirectionFilter(DirectionFilter.you);
      _heard(c.zh, '晚上好');
      _output(c.zh, 'Filtered');
      _complete(c.zh);
      c.tick(300);
      c.session.setDirectionFilter(DirectionFilter.both);
      _heard(c.zh, '晚上好');
      _output(c.zh, 'Good evening');
      _complete(c.zh);
      c.tick(200);
      expect(c.journal.traces('ignored').map((row) => row['reason']), ['echo', 'direction_filter']);
      expect(c.sentences.map((s) => s.translation), ['大家早上好', 'Good evening']);
      c.stop();
    });
  });

  test('an interruption and the next hearing in the same server frame belong to different turns', () {
    fakeAsync((a) {
      final c = _Conversation(a);
      _heard(c.en, 'First question');
      _output(c.en, '第一个问题');
      c.tick(200);
      _content(c.en, {'interrupted': true, 'inputTranscription': {'text': 'Another question'},
          'outputTranscription': {'text': '另一个问题'}});
      c.tick(100);
      _complete(c.en);
      c.tick();
      expect(c.sentences.map((s) => (s.heard, s.translation)), [
        ('First question', '第一个问题'), ('Another question', '另一个问题'),
      ]);
      c.stop();
    });
  });

  test('a person can repeat the translated words after the echo window on a previously silent lane', () {
    fakeAsync((a) {
      final mic = _FrameMic(a), c = _Conversation(a, mic: mic);
      mic.frames(5, 2000);
      _heard(c.en, 'Good morning');
      _output(c.en, '大家早上好');
      _audio(c.en, Uint8List(24000)..[0] = 7);
      _complete(c.en);
      mic.frames(88, 0);
      mic.frames(4, 2500);
      _heard(c.zh, '大家早上好');
      _output(c.zh, 'Good morning to everyone');
      _complete(c.zh);
      c.tick(100);
      expect(c.sentences.map((s) => s.translation), ['大家早上好', 'Good morning to everyone']);
      expect(c.journal.traces('ignored'), isEmpty);
      c.stop();
    });
  });

  test('voice arriving late for a closed text-only reply cannot become the beginning of the next voice', () {
    fakeAsync((a) {
      final c = _Conversation(a);
      _heard(c.zh, '马上出发');
      _output(c.zh, 'Leaving now');
      c.tick(2000);
      expect(c.sentences.single.state, SentenceState.textOnly);
      _audio(c.zh, [7, 8, 9]);
      c.tick(100);
      _heard(c.zh, '请等一下');
      _output(c.zh, 'Please wait');
      _audio(c.zh, [3, 4]);
      _complete(c.zh);
      c.tick(200);
      final next = c.sentences.last;
      expect(c.journal.clips['${next.id}_voice']!.$2, [3, 4]);
      c.stop();
    });
  });

  for (final revokeSelf in [false, true]) {
    test('live Start with just Google, fresh input after consent changes, both ears cut on revokeSelf=$revokeSelf', () {
      final paths = _fixtures();
      fakeAsync((a) {
        final w = _Google(), clock = FakeClock(a), mic = FakeMic(), backend = FakeAudio(clock);
        final c = AppController(paths: paths, clock: clock, mic: (_) => mic, backend: backend, windows: true,
            stages: (keys, s) => liveStages(keys, s, open: w.sockets.open));
        expect(c.saveKeys((store) => store.saveProfile(
            geminiApiKey: 'fixture', voiceRightsConfirmedSelf: true)), isNull);
        c..setEngine(_engine)
          ..setCloneSelfEnToZh(true)..setOtherSpeakerConsent(true);
        unawaited(c.start());
        a.elapse(const Duration(seconds: 1));
        final session = c.session!;
        expect((session.mode, c.activeEngine, mic.starts), ('live', _engine, 1));
        expect((session.speedups.earlyTranslation, session.speedups.voiceFromFirstClause), (false, true));
        expect((session.deadlines.translate.inSeconds, session.deadlines.firstAudio.inSeconds), (8, 8));
        expect(c.otherSpeakerConsent, isFalse);
        expect(w.sockets.opened, hasLength(2));
        for (final socket in w.sockets.opened) { expect(_generation(socket)['speechConfig'], _kore); }
        mic.away = true;
        c.setOtherSpeakerConsent(true);
        a.elapse(Duration.zero);
        expect(w.sockets.opened, hasLength(4));
        final copied = w.sockets.opened.skip(2).toList();
        for (final s in copied) {
          expect(_generation(s).containsKey('speechConfig'), isFalse);
          expect(s.sentJson.skip(1), [_packet(Uint8List(32000))]);
        }
        mic.away = false;
        for (final (target, heard, translated) in [('zh-Hans', 'See you', '再见'), ('en', '好的', 'Okay')]) {
          a.elapse(const Duration(milliseconds: 100));
          final s = w.to(target);
          _heard(s, heard);
          _output(s, translated);
          _audio(s, Uint8List(96000)..[0] = 1);
          _complete(s);
          a.flushMicrotasks();
        }
        expect(backend.queuedMs(0), greaterThan(0));
        expect(backend.queuedMs(1), greaterThan(0));
        mic.away = true;
        if (revokeSelf) { c.setCloneSelfEnToZh(false); } else { c.setOtherSpeakerConsent(false); }
        expect(copied.every((s) => s.closed), isTrue);
        expect([backend.queuedMs(0), backend.queuedMs(1)], [0, 0]);
        a.elapse(const Duration(seconds: 1));
        for (final s in w.sockets.opened.skip(4)) {
          expect(_generation(s)['speechConfig'], _kore);
          expect(s.sentJson.skip(1), [_packet(Uint8List(32000))]);
        }
        expect(w.sockets.opened, hasLength(6));
        w.to('en').drop();
        a.elapse(const Duration(seconds: 2));
        expect(w.to('en').sentJson.skip(1), [_packet(Uint8List(32000))]);
        unawaited(c.stop());
        a.elapse(const Duration(seconds: 3));
        c.dispose();
      });
    });
  }

  for (final (size, scale) in [(const Size(360, 640), 1.0), (const Size(320, 568), 2.0),
      (const Size(1280, 800), 1.0)]) {
    testWidgets('Gemini picker, key routing, consent and Start at $size × $scale', (tester) async {
      screen(tester, size, scale: scale);
      final clock = TesterClock(tester), w = _Google(), mic = FakeMic();
      final c = AppController(paths: _fixtures(), clock: clock, backend: FakeAudio(clock), mic: (_) => mic,
          windows: true, stages: (k, s) => liveStages(k, s, open: w.sockets.open));
      addTearDown(c.dispose);
      c.saveKeys((k) => k.saveProfile(apiKey: 'fixture', voiceRightsConfirmedSelf: true));
      await tester.pumpWidget(LiveTranslatorApp(controller: c));
      final home = find.byType(size.width > 800 ? ControlSidebar : CompactTopStrip);
      await press(tester, find.byTooltip('Settings'));
      await press(tester, keyed('engine-picker'));
      final option = find.text('Gemini 4 Live Translate (Google · global)');
      if (option.hitTestable().evaluate().isEmpty) {
        await tester.dragUntilVisible(option, find.byType(ListView).last, const Offset(0, -90));
      }
      await press(tester, option.last);
      expect(c.settingsStore.load().engine, _engine);
      expect(find.text('Next Start runs: $_title'), findsOneWidget);
      for (final text in ['Key missing', 'Model: $_model', 'Your voice to them: Stock voice (Kore)',
          'Their voice to you: Stock voice (Kore)', 'Clone my voice on Gemini 4 EN → ZH',
          'Uses your live voice when copying is enabled']) {
        expect(find.text(text), findsOneWidget);
      }
      expect(find.text('Gemini uses Kore until both speakers agree to voice copying on this microphone.'),
          findsOneWidget);
      expect(keyed('clone-frequency'), findsNothing);
      await press(tester, keyed('clone-self-switch'));
      expect(tester.widget<SwitchListTile>(keyed('other-speaker-consent-switch')).onChanged, isNull);
      await press(tester, find.text('Add the Google AI Studio key'));
      expect(keyed('gemini-key-field'), findsOneWidget);
      expect(find.textContaining('Add the key below'), findsOneWidget);
      await press(tester, keyed('close-settings-sheet'));
      final homeTitle = size.width >= 820 ? _title : 'Gemini 4';
      expect(find.descendant(of: home, matching: find.text(homeTitle)), findsOneWidget);
      await press(tester, keyed('start-stop'));
      expect((c.session, mic.starts, w.sockets.opened.length), (null, 0, 0));
      expect(c.missingKeyError, isTrue);
      await wait(tester, 2);
      c.saveKeys((store) => store.saveProfile(geminiApiKey: 'fixture-google', clearAlibaba: true));
      await tester.pump();
      expect(find.descendant(of: home, matching: find.text(homeTitle)), findsOneWidget);
      expect(find.descendant(of: home, matching: find.text('$_model · global')),
          size.width >= 820 ? findsOneWidget : findsNothing);
      expect(find.text('Start Live Translation'), findsOneWidget);
      expect(keyed('demo'), findsNothing);
      await press(tester, keyed('start-stop'));
      expect(c.session!.mode, 'live');
      expect(w.sockets.opened, hasLength(2));
      await press(tester, find.byTooltip('Settings'));
      expect(find.text('Running now: $_title'), findsOneWidget);
      expect(find.text('Key saved'), findsOneWidget);
      c.setEngine(EngineChoice.openrouterText);
      await tester.pump();
      await press(tester, keyed('other-speaker-consent-switch'));
      await press(tester, find.text('Yes, They Consented'));
      expect(find.text('Your voice to them: Voice copying (live)'), findsOneWidget);
      expect(find.text('Their voice to you: Voice copying (live)'), findsOneWidget);
      expect(keyed('clone-frequency'), findsNothing);
      expect(find.text('Clone my voice on Gemini 4 EN → ZH'), findsOneWidget);
      await press(tester, keyed('close-settings-sheet'));
      await press(tester, keyed('start-stop'));
      await wait(tester, 2);
      expect(tester.takeException(), isNull);
    });
  }
}
