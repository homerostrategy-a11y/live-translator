import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/config/paths.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/acoustic_speaker.dart';
import 'package:live_translator_2/pipeline/clock.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/turns.dart';
import 'package:live_translator_2/providers/openrouter/clef_decision.dart';
import 'package:live_translator_2/providers/paired_live.dart';
import 'package:live_translator_2/providers/transport.dart';
import 'package:live_translator_2/store/export.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/store/history.dart';
import 'package:live_translator_2/store/journal.dart';
import 'package:live_translator_2/store/retention.dart';
import 'package:live_translator_2/ui/controller.dart';
import 'package:live_translator_2/ui/history_view.dart';
import 'package:live_translator_2/ui/live_view.dart' show callStateLine;
import 'package:live_translator_2/ui/turn_presentation.dart';

import 'call_state_widget_test.dart' show TesterClock;
import 'fakes/fake_wire.dart';
import 'fakes/harness.dart' show FakeAudio, FakeClock;
import 'fakes/json_map.dart';

part 'stage11f_torture_cases.dart';

const _asr = 'conversation.item.input_audio_transcription';
const _won = '3만 원이에요', _price = "It's 30,000 won.";
const _profile = {
  'dashscope_api_key': 'fixture-ali+/=11',
  'dashscope_workspace_id': 'fixture-ws-1122',
  'gemini_api_key': 'fixture-gem+/=22',
  'openrouter_api_key': 'fixture-or+/=33',
};

typedef _Row = Map<String, Object?>;

class _Mic implements MicSource {
  late StreamController<Uint8List> input;
  String? startFailure;
  @override
  Future<Stream<Uint8List>> start() async {
    input = StreamController<Uint8List>();
    if (startFailure case final failure?) throw StateError(failure);
    return input.stream;
  }
  @override
  Future<void> stop() async { unawaited(input.close()); }
}

class _Output extends FakeAudio {
  _Output(super.clock);
  bool limited = false;
  final accepted = <double>[];

  @override
  int pushLane(int handle, int lane, Float32List monoSamples) {
    if (limited && queuedMs(lane) > 0) return -1;
    if (limited) accepted.add(monoSamples.first);
    return super.pushLane(handle, lane, monoSamples);
  }
}

class _Disk extends FileOps {
  _Disk() : super(pause: (_) => fail('unexpected blocking retry'));
  int locks = 0;
  final tries = <int>[];
  late Clock clock;

  @override
  void writeAtomic(File target, List<int> bytes, {bool once = false}) {
    if (target.path.endsWith('s1_voice.wav')) {
      tries.add(clock.nowMs);
      if (tries.length <= locks) throw const FileSystemException('temporary sharing violation');
    }
    super.writeAtomic(target, bytes, once: once);
  }
}

// The first two talkers share a fundamental but have different harmonic envelopes.
Uint8List _tone(int ms, int who, {double phase = 0, int gain = 8000}) {
  final pcm = ByteData(ms * 32);
  for (var i = 0; i < ms * 16; i++) {
    final t = 2 * math.pi * i / 16000, x = 150 * t + phase;
    final v = switch (who) {
      0 => math.sin(x) + .7 * math.sin(2 * x) + .4 * math.sin(3 * x) + .2 * math.sin(4 * x),
      1 => math.sin(x) + .5 * math.sin(10 * x) + .7 * math.sin(15 * x) + .4 * math.sin(18 * x),
      2 => math.sin(300 * t + phase),
      _ => math.sin(125 * t) + math.sin(260 * t),
    };
    pcm.setInt16(2 * i, (gain * v).round(), Endian.little);
  }
  return pcm.buffer.asUint8List();
}

Uint8List _voice(int level) => (Int16List(2400)..fillRange(0, 2400, level)).buffer.asUint8List();

void _event(FakeSocket socket, String type, String id, [_Row fields = const {}]) =>
    socket.serve({'type': type, 'item_id': id, ...fields});

class _Rig {
  _Rig(this.clock, this.dir) : audio = _Output(clock) {
    disk.clock = clock;
    final paths = AppPaths(sessionsDir: dir, ownKeys: file('profile.json'), settings: file('prefs.json'),
        glossary: file('terms.json'));
    paths.ownKeys.writeAsStringSync(jsonEncode(_profile));
    sockets.onOpen = _configure;
    c = AppController(paths: paths, windows: true, clock: clock, backend: audio, ops: disk, mic: (_) => mic,
        speakerEmbedder: const AcousticSpeakerEmbedder(useIsolate: false),
        stages: (keys, settings) => liveStages(keys, settings, open: sockets.open, http: http));
    c.settings = c.settings.copyWith(saveSourceAudio: true);
    addTearDown(() {
      if (c.session?.journal case final FileJournal log) log.finish();
      c.dispose();
    });
  }

  final Clock clock;
  final Directory dir;
  final mic = _Mic(), disk = _Disk(), sockets = FakeSockets();
  final http = FakeHttp((_) => throw StateError('Unexpected HTTP request'));
  final _Output audio;
  late final AppController c;
  final _lanes = <Lang, FakeSocket>{};
  final sentMs = <FakeSocket, int>{}, _counts = <FakeSocket, int>{};
  Session get s => c.session!;
  FileJournal get journal => s.journal as FileJournal;
  File file(String name) => File(joinPath(dir.path, name));
  File get markdown => file('${journal.callId}.md');
  CallRecord get record => CallRecord.fold(journal.callId, journal.file.readAsLinesSync());
  FakeSocket get en => _lanes[Lang.en]!;
  FakeSocket get zh => _lanes[Lang.zh]!;
  List<Sentence> get live => s.book.turns.expand((t) => t.sentences).toList();

  void _configure(FakeSocket socket) {
    if (socket.url.scheme == 'wss' && socket.url.queryParameters.containsKey('model')) {
      socket.serve({'type': 'session.created'});
    }
    socket.onJson = (ws, m) {
      if (m['setup'] case final JsonMap setup) {
        final config = setup['generationConfig'] as JsonMap;
        final to = (config['translationConfig'] as JsonMap)['targetLanguageCode'];
        _lanes[to == 'en' ? Lang.zh : Lang.en] = ws;
        ws.serve({'setupComplete': {}});
      }
      switch (m['type']) {
        case 'session.update':
          final translation = (m['session'] as JsonMap)['translation'];
          if (translation is JsonMap) {
            _lanes[translation['language'] == 'en' ? Lang.zh : Lang.en] = ws;
            sentMs[ws] = 0;
          }
          ws.serve({'type': 'session.updated'});
        case 'input_audio_buffer.append':
          // Measure wire time, including commit silence. Never retain an hour of base64 in the fake.
          final data = m['audio'] as String;
          final padding = data.endsWith('==') ? 2 : data.endsWith('=') ? 1 : 0;
          sentMs[ws] = sentMs[ws]! + (data.length ~/ 4 * 3 - padding) ~/ 32;
          ws.sentJson.removeLast();
        case 'input_text_buffer.commit':
          ws.serve({'type': 'response.audio.delta', 'delta': base64Encode(_voice(700))});
          ws.serve({'type': 'response.done'});
        case 'session.finish':
          ws.serve({'type': 'session.finished'});
      }
    };
  }

  void hear(FakeSocket ws, String id, String words, int length, {int? end, bool partial = false}) {
    final to = end ?? sentMs[ws]!;
    _event(ws, 'input_audio_buffer.speech_started', id, {'audio_start_ms': to - length});
    _event(ws, 'input_audio_buffer.speech_stopped', id, {'audio_end_ms': to});
    if (partial) {
      _event(ws, '$_asr.text', id, {'text': words});
    } else {
      _event(ws, '$_asr.completed', id, {'transcript': words});
    }
  }

  void reply(FakeSocket ws, String id, String text, {List<int> audio = const [500], bool bill = true}) {
    if (text.isNotEmpty) _event(ws, 'response.text.done', id, {'text': text});
    for (final level in audio) {
      _event(ws, 'response.audio.delta', id, {'delta': base64Encode(_voice(level))});
    }
    // Provider usage is cumulative per socket, and restarts on every new connection.
    final n = _counts[ws] = (_counts[ws] ?? 0) + (bill ? 1 : 0);
    _event(ws, 'response.done', id, {
      if (bill) 'usage': {'input_tokens': 10 * n, 'output_tokens': 5 * n},
    });
  }

  void checkStopped() {
    expect(s.stopped, isTrue);
    expect(s.book.partial, isNull);
    expect([s.inFlight, s.playback.length(Lang.en), s.playback.length(Lang.zh), c.unsavedLines], [0, 0, 0, 0]);
    expect(s.link.connected || c.mixer.isOpen || mic.input.hasListener, isFalse);
    expect(mic.input.isClosed, isTrue);
    expect(sockets.opened.where((ws) => !ws.closed), isEmpty);
    expect(FileJournal.isActive(dir, journal.callId), isFalse);
    expect([journal.lastError, journal.audioError], [null, null]);
  }
}

class _Call extends _Rig {
  _Call(this.time, Directory dir) : super(FakeClock(time, wallStart: DateTime(2000)), dir);

  final FakeAsync time;
  final music = _tone(1000, 3);

  void start(EngineChoice engine, {bool speakers = false, bool copy = false}) {
    c.settings = c.settings.copyWith(engine: engine, detectSpeakers: speakers, cloneSelfEnToZh: copy);
    unawaited(c.startLive());
    tick();
    expect(s.running, isTrue);
    expect(c.otherSpeakerConsent, isFalse);
  }

  void tick([int ms = 0]) => time.elapse(Duration(milliseconds: ms));

  void feed(int ms, {Uint8List? pcm, bool quiet = false, int step = 1000}) {
    final bytes = pcm ?? (quiet ? Uint8List(step * 32) : music);
    for (var at = 0; at < ms; at += step) {
      final n = math.min(step, ms - at), from = pcm == null ? 0 : at * 32;
      tick(n);
      mic.input.add(Uint8List.sublistView(bytes, from, from + n * 32));
      tick();
    }
  }

  void stop() {
    var done = false;
    unawaited(c.stop().then((_) { done = true; }));
    tick(3500);
    expect(done, isTrue);
    checkStopped();
    expect(time.pendingTimers, isEmpty);
    expect(time.microtaskCount, 0);
  }
}

void _speakers(_Call r) {
  final s = r.s, file = r.journal.recordingFile, a = _tone(1300, 0), b = _tone(1300, 1);
  r.disk.locks = 2;
  r.feed(180, pcm: Uint8List.sublistView(a, 0, 5760), step: 20);
  expect(file.lengthSync(), 44);
  r.feed(20, pcm: Uint8List.sublistView(a, 5760, 6400));
  expect(file.lengthSync(), 6444);
  r.feed(1100, pcm: Uint8List.sublistView(a, 6400));
  void say(FakeSocket ws, String id, String heard, String text, [int ms = 1300]) {
    r.hear(ws, id, heard, ms);
    r.reply(ws, id, text);
    r.tick();
  }

  say(r.en, 'a', 'Welcome back.', '欢迎回来。');
  expect(r.disk.tries, [1300]);
  expect(r.record.sentences.single['voice_wav'], isNull);
  r.feed(1300, pcm: b);
  expect(r.disk.tries, [1300, 1550, 1800]);
  final clip = r.record.sentences.single['voice_wav'] as String;
  final voice = readWav(File(r.c.history.audioPath(clip)).readAsBytesSync())!;
  expect(voice.sampleRate, 24000);
  expect(voice.pcm16, _voice(500));
  say(r.en, 'b', 'Ready to dance?', '准备跳舞吗？');
  r.feed(300, pcm: _tone(300, 1));
  say(r.en, 'short', 'OK', '好', 300);
  r.feed(1300, pcm: _tone(1300, 2));
  say(r.en, 'c', 'Watch carefully.', '仔细看。');
  expect(s.book.turns.map((t) => t.speakerId), ['spk_1', 'spk_2', null, 'spk_3']);
  expect(s.book.turns[2].sentences.single.heard, 'OK');
  expect(s.book.turns[2].speakerLabel, isNull);

  final paired = s.recognizer as PairedLiveSet, policy = paired.policy;
  s.renameSpeaker('spk_1', 'Mei');
  for (final (i, question, answer) in [(0, '我们开始吧。', 'Let us begin.'), (1, '音乐呢？', 'Where is the music?'),
      (2, '听节奏。', 'Listen to the rhythm.')]) {
    r.feed(1300, pcm: _tone(1300, i, phase: .6));
    say(r.zh, 'zh$i', question, answer);
  }
  expect(s.book.turns.skip(4).map((t) => t.speakerId), ['spk_1', 'spk_2', 'spk_3']);
  expect(s.book.turns.map((t) => t.speakerLabel),
      ['Mei', 'Speaker B', null, 'Speaker C', 'Mei', 'Speaker B', 'Speaker C']);
  r.feed(1000);
  say(r.zh, 'overlap', '一起说。', 'Together.', 1000);
  expect(r.live.last.overlapFlag, isTrue);
  expect(s.book.turns.last.tags.map((tag) => tag.label), contains('2+ voices'));
  expect(s.speakers.speakerCount, 3);
  expect(paired.policy, same(policy));
  expect([r.c.otherSpeakerConsent, r.c.voicePolicy.shouldClone(Lang.zh), paired.policy.otherSpeakerConsent],
      [false, false, false]);
  expect(r.live.every((s) => s.voiceConsents!.isEmpty), isTrue);

  r.feed(1000);
  r.c.setOtherSpeakerConsent(true);
  r.c.setOtherSpeakerConsent(false);
  s.setAudioMode(AudioRoutingMode.speakerEchoGuard);
  final muteAt = s.sampleClock.samples;
  say(r.en, 'guard', 'Listen now.', '现在听。', 1000);
  expect(s.isMicPausedBySpeaker, isTrue);
  r.feed(200);
  expect(s.ring.slice(muteAt, muteAt + 3200).every((byte) => byte == 0), isTrue);
  s.setAudioMode(AudioRoutingMode.headsetFullDuplex);
  expect(s.isMicPausedBySpeaker, isFalse);
  final traces = r.record.traces;
  expect(traces.where((t) => t['event'] == 'consent').map((t) => t['other_speaker_consent']), [true, false]);
  expect(traces.where((t) => t['event'] == 'speaker_guard').map((t) => (t['muted'], t['sample'])),
      [(true, muteAt), (false, muteAt + 3200)]);
}

void _musicAndOutages(_Call r) {
  final en = r.en, start = r.sentMs[en]!;
  _event(en, 'input_audio_buffer.speech_started', 'music', {'audio_start_ms': start});
  r.feed(14980);
  expect(r.sentMs[en], start + 14980);
  expect(r.s.book.partial, isNull);
  r.feed(20);
  expect(r.sentMs[en], start + 15100); // First 100 ms of the cap commit.
  r.feed(1000);
  expect(r.sentMs[en]! - r.sentMs[r.zh]!, 1200);
  _event(en, 'input_audio_buffer.speech_stopped', 'music', {'audio_end_ms': r.sentMs[en]});
  _event(en, '$_asr.failed', 'music');
  r.tick();
  expect(r.record.traces.where((t) => t['reason'] == 'speech_cap_commit'), hasLength(1));
  expect(r.s.reconnects, 0);

  for (final offline in [20000, 300000]) {
    final short = offline == 20000;
    r.feed(8000);
    if (short) {
      _event(r.en, 'input_audio_buffer.speech_started', 'pending', {'audio_start_ms': r.sentMs[r.en]! - 2000});
      _event(r.en, '$_asr.text', 'pending', {'text': 'Still speaking'});
      r.tick();
      expect(r.s.book.partial?.text, 'Still speaking');
    }
    final began = r.clock.nowMs, dials = <int>{};
    final prior = r.record.traces.length;
    r.sockets.failText = 'HandshakeException: CERTIFICATE_VERIFY_FAILED';
    r.sockets.failWhere = (_) {
      final since = r.clock.nowMs - began;
      dials.add(since);
      return since < offline;
    };
    r.en.drop();
    r.tick();
    r.feed(1000, step: 500);
    expect((r.s.recognizerDown, r.s.recognizerTlsError), (true, true));
    r.feed(offline - 1000, step: 500);
    expect(r.s.link.connected, isFalse);
    r.feed(short ? 3500 : 13500, step: 500);
    r.sockets.failWhere = null;
    expect((r.s.link.connected, r.s.showRecognizerStatus, r.s.recognizerTlsError), (true, false, false));
    final times = dials.toList();
    expect(times.take(4), [0, 500, 1500, 3500]);
    expect(times.last, short ? 23500 : 313500);
    expect([for (var i = 4; i < times.length; i++) times[i] - times[i - 1]], [
      ...List.filled(short ? 4 : 20, 5000),
      if (!short) ...[...List.filled(12, 10000), ...List.filled(6, 15000)],
    ]);
    final rows = r.record.traces.skip(prior).where((t) => t['event'] == 'connection');
    final repeated = rows.where((t) => t['state'] == 'failed_repeated').toList();
    expect(rows.where((t) => t['state'] == 'failed'), hasLength(3));
    expect(repeated.fold<int>(3, (n, t) => n + (t['count'] as int)), times.length - 1);
    expect(repeated.length, short ? 1 : inInclusiveRange(4, 6));
    for (var i = 1; i < repeated.length - 1; i++) {
      expect((repeated[i]['at_ms'] as int) - (repeated[i - 1]['at_ms'] as int), greaterThanOrEqualTo(60000));
    }
    final replay = short ? 15000 : 5000;
    // The retry timer fires just before the next 500 ms mic packet.
    final from = (began + times.last - 500 - replay) * 16;
    expect((rows.last['state'], rows.last['first_sample'], rows.last['replay_ms']), ('open', from, replay));
    r.feed(3500, step: 500); // Let the paced replay catch up while capture continues.
    expect([r.sentMs[r.en], r.sentMs[r.zh]], [replay + 4000, replay + 4000]);
    r.hear(r.en, 'recover', short ? 'Still speaking now.' : 'Back online.', replay, end: replay);
    r.reply(r.en, 'recover', short ? '还在说话。' : '恢复连接。');
    r.tick();
    expect((r.live.last.startSample, r.live.last.endSample), (from, from + replay * 16));
    expect(r.s.book.partial, isNull);
  }
}

WireResponse _transcript(String text) =>
    answer(200, [jsonEncode({'choices': [{'message': {'content': text}}]})]);

WireResponse _translated(String words) => answer(200, [
  'data: {"choices":[{"delta":{"content":"$words"},"finish_reason":"stop"}]}\n\n',
  'data: {"usage":{"prompt_tokens":100,"completion_tokens":20}}\n\ndata: [DONE]\n\n',
]);

void _languages(_Call r) {
  const counts = 'five, six, seven, eight';
  for (final (ws, heard, translated, expected) in [
    (r.zh, '五六七八', counts, 'same'),
    (r.en, counts, '五六七八', 'same'),
    (r.en, '5678', '5, 6, 7, 9', 'differ'),
  ]) {
    r.feed(3000);
    r.hear(ws, heard, heard, 1000);
    r.reply(ws, heard, translated);
    r.tick();
    expect(r.live.last.figures?.toJson()['verdict'], expected, reason: heard);
  }

  final listens = <Completer<WireResponse>>[];
  final sources = <Object?>[];
  r.http.handler = (request) {
    final body = request.json;
    if (body['model'] == 'qwen3-asr-flash') {
      listens.add(Completer<WireResponse>());
      return listens.last.future;
    }
    final source = (body['translation_options'] as JsonMap)['source_lang'];
    sources.add(source);
    return _translated(source == 'Korean' ? _price : source == 'Chinese' ? 'Good' : '好');
  };
  for (final rescue in [true, false]) {
    final id = rescue ? 'accent' : 'won';
    r.feed(3000);
    r.hear(r.zh, id, rescue ? '안녕하세요' : _won, 1000);
    if (rescue) {
      r.reply(r.zh, id, 'Ready');
    } else {
      r.reply(r.zh, id, '', audio: [], bill: false); // An empty bound answer forces stock MT and TTS.
    }
    r.feed(400);
    expect(listens, hasLength(2));
    expect(r.http.requests.skip(r.http.requests.length - 2).map((q) => (q.json['asr_options'] as JsonMap)['language']),
        ['zh', null]);
    listens.last.complete(_transcript(rescue ? 'Ready' : _won));
    r.tick();
    expect(r.live.last.state, SentenceState.rehearing);
    listens.first.complete(_transcript(rescue ? '准备好了' : ''));
    listens.clear();
    r.feed(300);
    final turn = r.s.book.turns.last, s = turn.sentences.single;
    expect((s.lang, s.reheard, s.usage.rehear.audioMs, s.state), (Lang.zh, true, 2000, SentenceState.played));
    if (rescue) {
      expect((s.heard, s.translation, s.detectedLang), ('准备好了', 'Ready', null));
      expect(sources, isEmpty);
    } else {
      expect((s.heard, s.translation, s.detectedLang), (_won, _price, 'ko'));
      expect(turn.tags.singleWhere((t) => t.label == '한국어').warning, isFalse);
      expect(turn.marks, isNot(anyOf(contains(TurnMark.figures), contains(TurnMark.pending))));
      expect((s.figures, s.hasFigures), (null, false));
      expect(r.record.sentences.last['cost_cny'], .002149);
      expect(sources, ['Korean']);
    }
  }

  r.feed(2000);
  final start = r.s.sampleClock.samples;
  r.feed(400, quiet: true);
  r.feed(3200, pcm: _tone(3200, 0));
  r.feed(320, quiet: true);
  r.feed(2480, pcm: _tone(2480, 1, gain: 1895)); // -12 dB RMS after accounting for the different harmonics.
  const first = '我觉得这个方案不错。', second = 'What do you think about the price?';
  r.hear(r.zh, 'split', '$first $second', 6400);
  r.reply(r.zh, 'split', 'discard this blended answer', audio: [], bill: false);
  r.feed(500);
  final split = r.live.skip(r.live.length - 2).toList(), cut = start + 3760 * 16;
  expect(split.map((s) => (s.lang, s.heard, s.translation)), [(Lang.zh, first, 'Good'), (Lang.en, second, '好')]);
  expect(split.map((s) => (s.startSample, s.endSample)), [(start, cut), (cut, start + 6400 * 16)]);
  expect(split.first.turnId, isNot(split.last.turnId));
  expect(split.map((s) => s.speakerId), ['spk_1', 'spk_2']);
  expect(sources, ['Korean', 'Chinese', 'English']);
  expect(r.record.sentences.where((row) => row['split_bilingual'] == true), hasLength(2));
  expect(r.sockets.opened.expand((ws) => ws.sent('input_text_buffer.append')).map((m) => m['text']),
      unorderedEquals([_price, 'Good', '好']));

  for (final text in ['这个动作 step turn five six seven eight 回来', '我觉得 we should do it',
      "但是我觉得，it's too expensive."]) {
    final cards = r.s.book.totalTurns;
    r.feed(3000);
    r.hear(r.zh, text, text, 1000);
    r.reply(r.zh, text, 'Stay together.');
    r.tick();
    expect(r.s.book.totalTurns, cards + 1);
    final turn = r.s.book.turns.last;
    expect((turn.lang, turn.sentences.single.heard, turn.translation), (Lang.zh, text, 'Stay together.'));
  }
  expect(sources, hasLength(3));
}

void _blockedEar(_Call r) {
  r.feed(2000);
  r.hear(r.en, 'slow', 'Hold the line.', 800);
  r.tick();
  final slow = r.live.last, before = r.audio.pushedMs.first;
  r.audio.limited = true;
  r.feed(1000);
  r.hear(r.en, 'fast', 'Go ahead.', 800);
  r.reply(r.en, 'fast', '请继续。', audio: [1000, 2000, 3000]);
  r.feed(2499);
  expect(r.audio.accepted, isEmpty);
  r.feed(1);
  expect(r.audio.accepted, hasLength(1));
  expect(r.c.mixer.refusedPushes, greaterThan(0));
  r.reply(r.en, 'slow', '请稍候。', audio: []);
  r.feed(500);
  expect((slow.translation, slow.state, slow.reason), ('请稍候。', SentenceState.textOnly, 'voice_wait_timeout'));
  expect(r.live.last.state, SentenceState.played);
  expect(r.audio.pushedMs.first - before, 300);
  final accepted = r.audio.accepted;
  expect(accepted, hasLength(3));
  expect(accepted[0] < accepted[1] && accepted[1] < accepted[2], isTrue);
  r.audio.limited = false;
}

void _checkWav(File file, int ms) {
  final raf = file.openSync();
  try {
    final head = raf.readSync(44), h = ByteData.sublistView(head);
    expect(raf.lengthSync(), 44 + ms * 32);
    expect(ascii.decode(head.sublist(0, 4)), 'RIFF');
    expect(ascii.decode(head.sublist(8, 16)), 'WAVEfmt ');
    expect(ascii.decode(head.sublist(36, 40)), 'data');
    expect([for (final at in [4, 16, 24, 28, 40]) h.getUint32(at, Endian.little)],
        [36 + ms * 32, 16, 16000, 32000, ms * 32]);
    expect([for (final at in [20, 22, 32, 34]) h.getUint16(at, Endian.little)], [1, 1, 2, 16]);
  } finally {
    raf.closeSync();
  }
}

void main() {
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('lt2_stage11f_');
    addTearDown(() => dir.deleteSync(recursive: true));
  });

  test('60 minutes of live Qwen, outages, bilingual voices, playback pressure and durable billing', () {
    FakeAsync(includeTimerStackTrace: false).run((time) => _hour(_Call(time, dir)));
  });

  testWidgets('live History stays read-only, then indexes renamed speakers and keeps the newest WAV',
      (tester) => _history(tester, dir));

  test('paired Qwen and Gemini preserve every rapid reply through races, handovers and Stop', () {
    fakeAsync((time) {
      final r = _Call(time, dir);
      for (final engine in [EngineChoice.qwenLive, EngineChoice.gemini4Live]) {
        _race(r, engine);
      }
    });
  });

  test('redact profile and Clef secrets across engine failures and revoke partner consent immediately', () {
    fakeAsync((time) {
      final r = _Call(time, dir);
      expect(r.c.saveKeys((store) => store.saveProfile(selfVoiceId: 'fixture-voice', voiceRightsConfirmedSelf: true)),
          isNull);
      for (final engine in [EngineChoice.qwenLive, EngineChoice.gemini4Live]) {
        _privatePair(r, engine);
      }
      _privateRouter(r);
      r.mic.startFailure = _fault;
      r.c.settings = const AppSettings();
      unawaited(r.c.startLive());
      r.tick(3000);
      expect(r.c.error, contains('[REDACTED]'));
      r.checkStopped();
      _checkPrivacy(r);
      expect(time.pendingTimers, isEmpty);
    });
  });
}
