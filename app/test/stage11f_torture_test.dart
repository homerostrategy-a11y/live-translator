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

void _hour(_Call r) {
  r.start(EngineChoice.qwenLive, speakers: true);
  _speakers(r);
  _musicAndOutages(r);
  _languages(r);
  _blockedEar(r);

  // Pass the 128-item Qwen cache on each connection and the 120-card live window.
  const exchangeCount = 264;
  final exchanges = <String>[], voices = [_tone(600, 0), _tone(600, 1)];
  for (var n = 0; n < exchangeCount; n++) {
    final ws = n.isEven ? r.en : r.zh;
    final text = n.isEven ? 'Measure $n' : '节拍$n';
    exchanges.add(text);
    r.feed(11400);
    r.feed(600, pcm: voices[n % 2]);
    r.hear(ws, 'beat$n', text, 600);
    r.reply(ws, 'beat$n', n.isEven ? '节拍$n' : 'Measure $n');
    r.tick();
    expect(r.s.book.turns.last.speakerId, n.isEven ? 'spk_1' : 'spk_2');
    expect(r.s.book.turns.length, lessThanOrEqualTo(120));
    expect(r.s.inFlight, lessThanOrEqualTo(3));
    expect(r.s.ring.bytes, 1920000);
  }
  r.feed(3599700 - r.clock.nowMs);
  r.hear(r.en, 'last', 'Thank you.', 600);
  r.reply(r.en, 'last', '谢谢。');
  r.feed(300, quiet: true, step: 20);
  expect(r.s.sampleClock.samples, 57600000);
  expect(r.s.book.turns, hasLength(120));
  expect(r.s.inFlight, 0);
  r.stop();
  expect(r.http.closes, 1);
  _checkWav(r.journal.recordingFile, 3600000);
  final call = r.record, end = call.end!, rows = call.sentences;
  expect((call.start['build'], end['duration_ms'], end['reconnects']), (appVersion, 3600000, 2));
  expect(end['voices_dropped_for_backlog'], 0);
  expect(end['refused_pushes'], r.c.mixer.refusedPushes);
  expect(end['sentences'], rows.length);
  expect(end['turns'], call.summary.turns);
  expect(rows.map((row) => row['heard_text']).where(exchanges.toSet().contains), exchanges);
  expect(rows.last['translated_text'], '谢谢。');
  expect(rows.where((row) => row['state'] != 'played').map((row) => row['reason']), ['voice_wait_timeout']);
  expect(rows.where((row) => row['speaker_label'] == 'Mei').map((row) => row['lang']), containsAll(['en', 'zh']));
  expect(rows.singleWhere((row) => row['heard_text'] == 'OK')['speaker_label'], isNull);
  final ko = rows.singleWhere((row) => row['detected_lang'] == 'ko');
  expect((ko['heard_text'], ko['translated_text'], figureMark(ko)), (_won, _price, null));
  expect(rows.where((row) => row['heard_text'] == '一起说。').single['overlap'], isTrue);
  final md = r.markdown.readAsStringSync();
  expect(md, renderMarkdown(call));
  expect(md, allOf(contains('60 min 0 s'), contains('Mei (ZH)'), contains('2+ voices'), contains('$_won | $_price')));
  expect(md.split('\n').singleWhere((line) => line.contains(_won)),
      isNot(anyOf(contains('Figures differ'), contains('figures pending'))));

  // Each reconnect precedes the next 500 ms mic frame. Only 15 s and 5 s of missed audio get replayed.
  final usage = end['usage'] as JsonMap;
  const paid = 20 + exchangeCount + 1; // Scripted live answers, alternating exchanges and the farewell.
  const sent = 3600000 - 23000 - 313000 + 15000 + 5000;
  expect(rows.length, paid + 3); // Two split clauses plus the empty Korean response.
  expect(usage, {
    'asr_audio_ms': sent, 'rehear_audio_ms': 4000,
    'mt_requests': paid + 1, 'mt_input_tokens': paid * 10, 'mt_output_tokens': paid * 5,
    'tts_requests': 0, 'tts_chars': 0, 'fallback_mt_requests': 3, 'fallback_mt_input_tokens': 300,
    'fallback_mt_output_tokens': 60, 'fallback_tts_requests': 3, 'fallback_tts_chars': 22,
  });
  // Sentence durations cover the recording through the last word, including outages and excluding the quiet tail.
  for (final key in usage.keys) {
    final sum = rows.fold<int>(0, (n, row) => n + (((row['usage'] as JsonMap)[key] as int?) ?? 0));
    expect(sum, key == 'asr_audio_ms' ? 3599700 : usage[key], reason: key);
  }
  // Each live reply costs 10×40 + 5×140 millionths of a yuan. Add 4 s of ASR, 3 MT requests and 22 stock characters.
  const micros = paid * 1100 + 880 + 3 * 109 + 2200;
  expect(end['cost_cny'], micros / 1000000);
  expect(rows.fold<int>(0, (n, row) => n + ((row['cost_cny'] as num) * 1000000).round()), micros);
}

// Use real recording paths and deletion, but vary their reported sizes without allocating gigabytes.
class _Size extends Fake implements FileStat {
  _Size(this.size, this.modified);
  @override
  final int size;
  @override
  final DateTime modified;
  @override
  FileSystemEntityType get type => FileSystemEntityType.file;
}

class _Recording extends Fake implements File {
  _Recording(this.file, this.mb, this.date);
  final File file;
  int mb;
  final DateTime date;
  @override
  Uri get uri => file.uri;
  @override
  String get path => file.path;
  @override
  FileStat statSync() => _Size(mb * 1024 * 1024, date);
  @override
  bool existsSync() => file.existsSync();
  @override
  void deleteSync({bool recursive = false}) => file.deleteSync();
}

class _Recordings extends Fake implements Directory {
  _Recordings(this.absolute, this.wavs);
  @override
  final Directory absolute;
  final List<_Recording> wavs;
  @override
  bool existsSync() => true;
  @override
  List<FileSystemEntity> listSync({bool recursive = false, bool followLinks = true}) =>
      wavs.where((f) => f.existsSync()).toList();
}

Future<void> _history(WidgetTester tester, Directory dir) async {
  final r = _Rig(TesterClock(tester), dir), c = r.c;
  final old = FileJournal(dir, 'session_0000');
  old.append({'type': 'session_start', 'recording': old.startRecording(16000)});
  old.recordAudio(_tone(300, 0));
  old.append({'type': 'sentence', 'id': 's1', 'turn_id': 't1', 'heard_text': 'Yesterday',
      'start_sample': 0, 'end_sample': 4800});
  old.append({'type': 'session_end', 'duration_ms': 300});
  old.finish();
  final saved = c.loadCall(old.callId)!;
  final replay = c.heardReplay(saved, saved.sentences.single)!;
  final before = c.history.file.readAsBytesSync();
  r.sockets.failText = 'HandshakeException: certificate rejected';
  r.sockets.failWhere = (_) => r.clock.nowMs < 1200;
  final started = c.startLive();
  await tester.pump();
  await tester.pumpWidget(MaterialApp(home: ListenableBuilder(listenable: c,
      builder: (context, _) => callStateLine(context, r.s))));
  await tester.pump(const Duration(seconds: 1));
  await started;
  expect(find.textContaining('Network certificate blocked'), findsOneWidget);
  await tester.pump(const Duration(milliseconds: 500));
  expect(find.textContaining('Network certificate blocked'), findsNothing);
  expect(r.s.link.connected && c.mixer.isOpen, isTrue);
  final closes = r.audio.closes, id = r.journal.callId;

  Future<void> say(FakeSocket ws, int who, String words, String reply) async {
    r.mic.input.add(_tone(1300, who));
    await tester.pump();
    r.hear(ws, 'line$who', words, 1300);
    r.reply(ws, 'line$who', reply);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
  }

  await say(r.en, 0, 'At the studio', '在舞室');
  await tester.pumpWidget(MaterialApp(home: HistoryView(controller: c)));
  await tester.pump();
  expect(find.text('Live call active — History is read-only'), findsOneWidget);
  expect(find.text('Yesterday'), findsOneWidget);
  expect(find.text('At the studio'), findsNothing);
  expect(HistoryIndex(dir).list().map((item) => item.id), [old.callId]);
  expect(c.loadCall(id), isNull);
  expect(c.history.file.readAsBytesSync(), before);
  for (var i = 0; i < 5; i++) {
    c.stopReplay();
    const blocked = 'Stop the live call before replaying or deleting.';
    expect([replay(), c.replay('$id.wav', Lang.zh)], [blocked, blocked]);
    for (final target in [old.callId, id]) {
      expect(() => c.deleteCall(target), throwsStateError);
      expect(() => c.exportCall(target), throwsStateError);
    }
    expect((c.running, c.mixer.isOpen, r.audio.closes), (true, true, closes));
  }
  expect(old.file.existsSync(), isTrue);
  expect(r.markdown.existsSync(), isFalse);
  await tester.pump(const Duration(milliseconds: 1100));
  await say(r.zh, 1, '请打开窗户。', 'Open the window.');
  expect(r.s.book.turns.map((t) => t.speakerId), ['spk_1', 'spk_2']);
  r.s.renameSpeaker('spk_2', 'Linnea');
  expect((r.s.book.turns.last.speakerLabel, c.otherSpeakerConsent), ('Linnea', false));
  expect(r.audio.pushedMs, [100, 100]);
  final stopped = c.stop();
  c.stopReplay();
  expect(() => c.deleteCall(id), throwsStateError);
  await tester.pump(Duration.zero);
  await tester.pump(const Duration(seconds: 4));
  await stopped;
  await tester.pump();
  r.checkStopped();
  expect(find.textContaining('read-only'), findsNothing);
  expect(find.text('At the studio'), findsOneWidget);
  final search = find.byKey(const ValueKey('history-search'));
  for (final q in ['窗', '打开窗户', 'WINDOW', 'linnea']) {
    await tester.enterText(search, q);
    await tester.pump();
    expect(find.text('At the studio'), findsOneWidget, reason: q);
    expect(find.text('Yesterday'), findsNothing);
    await tester.enterText(search, 'absent phrase');
    await tester.pump();
    expect(find.text('At the studio'), findsNothing);
  }
  final now = r.clock.wallNow, newest = _Recording(r.journal.recordingFile, 500, now);
  final older = _Recording(old.recordingFile, 1000, now.subtract(const Duration(days: 1)));
  final files = _Recordings(dir, [newest, older]);
  for (final mb in [500, 501, 1800]) {
    newest.mb = mb;
    pruneRecordings(files, now: now, keepNewest: true);
    expect(older.existsSync(), mb == 500);
    expect(newest.existsSync(), isTrue);
    _checkWav(newest.file, 2600);
    expect(c.loadCall(id)!.sentences.last['speaker_label'], 'Linnea');
  }
  expect(c.exportCall(id)!.readAsStringSync(), contains('Linnea (ZH)'));
  expect(c.listCalls().map((item) => item.id), [id, old.callId]);
  await tester.pumpWidget(const SizedBox.shrink());
}

void _geminiInput(FakeSocket ws, String words, {bool finished = true}) => ws.serve({
  'serverContent': {'inputTranscription': {'text': words, 'finished': finished}},
});

void _geminiReply(FakeSocket ws, String first, [String rest = '']) {
  for (final part in [first, if (rest.isNotEmpty) rest]) {
    ws.serve({'serverContent': {'outputTranscription': {'text': part}}});
  }
  ws.serve({'serverContent': {'turnComplete': true}});
}

typedef _Line = (String, String?);

void _compareOrder(_Call r, List<_Line> expected) {
  final cards = r.s.book.turns, rows = r.record.sentences;
  expect(r.live.map((s) => (s.heard, s.translation)), expected);
  expect(rows.map((row) => (row['heard_text'], row['translated_text'])), expected);
  expect(cards.map((t) => t.sentences.single.id), rows.map((row) => row['id']));
  expect(rows.map((row) => row['turn_id']), cards.map((t) => t.id));
  expect(cards.map((t) => t.id).toSet(), hasLength(expected.length));
  for (var i = 1; i < rows.length; i++) {
    expect(rows[i]['start_sample'] as int, greaterThan(rows[i - 1]['start_sample'] as int));
  }
}

void _race(_Call r, EngineChoice engine) {
  r.start(engine);
  final qwen = engine == EngineChoice.qwenLive, expected = <_Line>[];
  void switchTo(DirectionFilter filter) {
    r.c.setDirectionFilter(filter);
    r.tick();
    expect((r.s.recognizer as PairedLiveSet).directionSockets.length, filter == DirectionFilter.both ? 2 : 1);
  }

  void exchange(Lang lang, String heard, String answer, {int gap = 0, bool peer = false}) {
    final en = lang == Lang.en, owner = en ? r.en : r.zh, other = en ? r.zh : r.en;
    final id = 'turn${expected.length}';
    if (gap > 0) r.feed(gap, quiet: true);
    r.feed(600);
    if (qwen) {
      r.hear(owner, id, heard, 600);
      r.reply(owner, id, answer);
    } else {
      _geminiInput(owner, heard);
      _geminiReply(owner, answer);
    }
    r.tick();
    if (peer) {
      if (qwen) {
        r.hear(other, 'peer$id', heard, 600);
        r.reply(other, 'peer$id', 'Wrong lane', audio: [], bill: false);
      } else {
        _geminiInput(other, heard);
      }
      r.tick();
    }
    expected.add((heard, answer));
  }

  r.feed(600);
  if (qwen) {
    r.hear(r.en, 'amount', 'fifteen', 600, partial: true);
    r.tick();
    expect(r.s.book.partial?.text, 'fifteen');
    exchange(Lang.zh, '哪里？', 'Where?');
    expect(r.live.single.heard, '哪里？');
    r.reply(r.en, 'amount', '十五');
    r.tick();
    expect(r.live.first.figures?.differ, isFalse);
    expected.insert(0, ('fifty', '十五'));
  } else {
    _geminiInput(r.en, 'Meet me', finished: false);
    _geminiReply(r.en, '在车站', '见我');
    r.tick();
    expect(r.live.single.heard, 'Meet me');
    _geminiInput(r.en, ' at the station.');
    r.tick();
    expected.add(('Meet me at the station.', '在车站见我'));
    _geminiInput(r.zh, 'Meet me at the station.');
    r.tick();
    exchange(Lang.zh, '哪一站？', 'Which station?', peer: true);
  }
  exchange(Lang.en, 'Central park.', '中央公园。', gap: 50, peer: true);
  exchange(Lang.zh, '明天吗？', 'Tomorrow?', gap: 150, peer: true);
  if (qwen) {
    for (var i = 0; i < 2; i++) {
      _event(r.en, '$_asr.completed', 'amount', {'transcript': 'fifty'});
    }
    r.tick();
    expect(r.live.first.figures?.differ, isTrue);
    expect((r.record.sentences.first['figures'] as JsonMap)['verdict'], 'differ');
  }
  expect(r.record.sentences.where((s) => s['heard_revised'] == true), hasLength(1));
  _compareOrder(r, expected);

  for (var i = 0; i < 8; i++) {
    exchange(Lang.en, 'Is room $i available?', '$i号房有空吗？', gap: i.isEven ? 0 : 150, peer: true);
    exchange(Lang.zh, '请走$i号门。', 'Please take gate $i.', gap: i * 20, peer: true);
  }
  switchTo(DirectionFilter.you);
  if (qwen) {
    final old = r.en;
    r.feed(600);
    r.hear(old, 'rejected', 'One moment', 600, partial: true);
    r.tick();
    expect(r.s.book.partial?.text, 'One moment');
    switchTo(DirectionFilter.them);
    old.serve({'type': 'error', 'error': {'item_id': 'rejected', 'code': 'data_inspection_failed'}});
    r.tick();
    expect(r.s.book.partial, isNull);
    expect(r.live.last.state, SentenceState.notTranslated);
    expected.add(('One moment', null));
  } else {
    exchange(Lang.en, 'Are you ready?', '准备好了吗？');
    switchTo(DirectionFilter.them);
  }
  exchange(Lang.zh, '开始吧。', 'Begin.');
  switchTo(DirectionFilter.you);
  exchange(Lang.en, 'Slow down.', '慢一点。');
  switchTo(DirectionFilter.both);
  exchange(Lang.zh, '再来。', 'Again.');
  _compareOrder(r, expected);
  if (!qwen) {
    r.feed(600);
    _geminiInput(r.en, 'We will', finished: false);
    r.tick();
    expect(r.s.book.partial?.text, 'We will');
    unawaited(r.c.stop());
    r.tick();
    expect((r.s.stopped, r.live.last.heard), (false, 'We will'));
    r.tick(300);
    _geminiInput(r.en, ' meet tomorrow.');
    _geminiReply(r.en, '明天', '见。');
    expected.add(('We will meet tomorrow.', '明天见。'));
  }
  r.stop();
  _compareOrder(r, expected);
  final saved = r.record;
  expect(saved.end!['sentences'], expected.length);
  expect(saved.end!['turns'], expected.length);
  expect(saved.traces.where((t) => t['event'] == 'direction_filter').map((t) => t['filter']),
      ['you', 'them', 'you', 'both']);
  expect(saved.sentences.where((s) => s['state'] == 'not_translated').map((s) => s['heard_text']),
      qwen ? ['One moment'] : isEmpty);
  expect(saved.reconnects, 0);
}

const _clef = 'fixture-clef+/=44', _account = 'fixture-cloud-account';
final _secrets = [
  for (final value in [..._profile.values, _clef, _account]) ...[value, Uri.encodeQueryComponent(value)],
];
final _fault = 'provider failure ${_profile.values.join(' ')} '
    '${_profile.values.map(Uri.encodeQueryComponent).join(' ')} Authorization: Bearer $_clef';

void _clean(String text) {
  for (final value in _secrets) {
    expect(text.toLowerCase(), isNot(contains(value.toLowerCase())));
  }
}

void _checkPrivacy(_Call r) {
  final call = r.record;
  expect(call.start['type'], 'session_start');
  expect(call.end!['type'], 'session_end');
  expect(call.start['clone_other'], isNot(true));
  expect(r.c.otherSpeakerConsent, isFalse);
  expect(r.c.voicePolicy.shouldClone(Lang.zh), isFalse);
  final errors = [r.c.error, r.s.link.lastConnectError, r.s.refusal?.text, r.c.redact(_fault)];
  _clean(jsonEncode([call.start, call.traces, call.sentences, call.end, errors]));
  _clean(r.journal.file.readAsStringSync()); // Includes obsolete patches absent from the fold.
  _clean(r.markdown.readAsStringSync());
  expect(r.c.redact(_fault), contains('[REDACTED]'));
}

void _clefFailures(_Call r) {
  for (final cloud in [true, false]) {
    final http = FakeHttp((_) => throw StateError('$_fault $_account $_clef'));
    final clef = cloud ? ClefOmniDecision.cloudflare(_clef, http, accountId: _account) :
        ClefOmniDecision(_clef, http);
    for (final status in [0, 503, 200]) {
      if (status != 0) http.handler = (_) => answer(status, ['{"error":"$_fault $_clef $_account"}']);
      Object? outcome = 'waiting';
      final hint = '$_fault $_clef ${Uri.encodeQueryComponent(_clef)}${cloud ? ' $_account' : ''}';
      unawaited(clef.classify(_tone(400, 0), transcriptHint: hint).then((value) { outcome = value; }));
      r.tick();
      expect(outcome, isNull);
      _clean(http.requests.last.body);
      expect(http.requests.last.body, contains('[REDACTED]'));
    }
    expect(http.requests, hasLength(3));
    http.close();
  }
}

void _privatePair(_Call r, EngineChoice engine) {
  final qwen = engine == EngineChoice.qwenLive;
  r.sockets..failNext = 2..failText = _fault;
  r.start(engine, copy: true);
  r.tick(200);
  final pair = r.s.recognizer as PairedLiveSet;
  expect(r.s.link.connected, isTrue);
  expect(r.record.traces.singleWhere((t) => t['state'] == 'failed')['reason'], contains('[REDACTED]'));
  expect(pair.voiceConsents(Lang.zh), isEmpty);
  r.c.setOtherSpeakerConsent(true);
  r.tick();
  final copying = r.zh;
  expect(pair.voiceConsents(Lang.zh), contains(Lang.zh));
  r.feed(600);
  if (qwen) {
    r.hear(copying, 'granted', '欢迎', 600);
    r.reply(copying, 'granted', 'Welcome');
  } else {
    _geminiInput(copying, '欢迎');
    copying.serve({'serverContent': {'modelTurn': {'parts': [
      {'inlineData': {'data': base64Encode(_voice(400)), 'mimeType': 'audio/pcm;rate=24000'}},
    ]}}});
    _geminiReply(copying, 'Welcome');
  }
  r.tick();
  expect(r.s.playback.length(Lang.en), 1);
  expect(r.audio.queuedMs(1), 100);
  r.c.setOtherSpeakerConsent(false);
  expect(r.c.otherSpeakerConsent || pair.policy.otherSpeakerConsent, isFalse);
  expect(copying.closed, isTrue);
  expect((r.s.playback.length(Lang.en), r.audio.queuedMs(1)), (0, 0));
  expect(r.live.single.reason, 'voice_consent_revoked');
  r.tick();
  expect(r.zh, isNot(same(copying)));
  expect(pair.voiceConsents(Lang.zh), isEmpty);
  r.en.drop(reason: _fault);
  r.tick();
  expect(r.s.reconnects, 1);
  expect(r.s.link.connected, isTrue);
  if (qwen) {
    r.feed(600);
    r.hear(r.en, 'bad', 'Still heard', 600, partial: true);
    r.en.serve({'type': 'error', 'error': {'code': 'data_inspection_failed', 'item_id': 'bad', 'message': _fault}});
    r.tick();
    expect(r.live.last.state, SentenceState.notTranslated);
    r.http.handler = (q) => (q.json['asr_options'] as JsonMap)['language'] == 'zh'
        ? throw StateError(_fault) : answer(500, [jsonEncode({'message': _fault})]);
    r.feed(1000);
    r.hear(r.zh, 'foreign', _won, 1000);
    r.reply(r.zh, 'foreign', '', audio: [], bill: false);
    r.feed(500);
    final failures = r.record.traces.where((t) => ['rehear_request', 'rehear_auto_request'].contains(t['event']));
    expect(failures.map((t) => t['error']), [contains('[REDACTED]'), contains('[REDACTED]')]);
    r.http.handler = (request) {
      final source = (request.json['translation_options'] as JsonMap)['source_lang'];
      return source == 'Chinese' ? _translated('Hello') : answer(502, [jsonEncode({'message': _fault})]);
    };
    r.sockets.failWhere = (url) => url.queryParameters['model'] == 'qwen3-tts-flash-realtime';
    r.feed(2000);
    r.hear(r.zh, 'mixed', '我觉得这个方案不错。 What do you think about the price?', 2000);
    r.reply(r.zh, 'mixed', '', audio: [], bill: false);
    r.tick();
    r.sockets.failWhere = null;
    expect(r.live.last.state, SentenceState.notTranslated);
    expect(r.record.traces.where((t) => t['event'] == 'voice_request' && t['error'] != null)
        .any((t) => '${t['error']}'.contains('[REDACTED]')), isTrue);
    _clefFailures(r);
  } else {
    r.en.serve('invalid frame $_fault');
    r.tick(500);
    expect(r.s.reconnects, 2);
    expect(r.s.link.connected, isTrue);
  }
  // End the conversation with permission still granted. The next engine must ask again.
  r.c.setOtherSpeakerConsent(true);
  r.tick();
  expect(r.c.otherSpeakerConsent, isTrue);
  r.zh.serve({'type': 'error', 'error': {
    if (qwen) 'code': 'InvalidApiKey' else 'status': 'PERMISSION_DENIED',
    'message': _fault, 'details': [_fault],
  }});
  r.tick();
  expect(r.s.refusal?.text, contains('[REDACTED]'));
  r.stop();
  expect(r.record.end!['refusal'], contains('[REDACTED]'));
  expect(r.record.traces.where((t) => t['event'] == 'consent').map((t) => t['other_speaker_consent']),
      [true, false, true]);
  _checkPrivacy(r);
}

void _privateRouter(_Call r) {
  r.http.warmError = StateError(_fault);
  r.start(EngineChoice.openrouterText);
  r.c.setOtherSpeakerConsent(true);
  expect(r.c.otherSpeakerConsent, isFalse);
  void speak() {
    r.feed(800);
    r.feed(800, quiet: true);
  }

  r.http.handler = (_) => throw StateError(_fault);
  speak();
  expect(r.live.single.reason, 'stt_failed');
  expect(r.record.sentences.single['error'], contains('[REDACTED]'));
  r.http.handler = (q) {
    if (q.url.path.endsWith('transcriptions')) {
      return answer(200, [jsonEncode({'text': 'Open the door. $_fault', 'language': 'en'})]);
    }
    return answer(200, ['data: ${jsonEncode({'error': {'code': 500, 'message': _fault}})}\n\n']);
  };
  speak();
  expect(r.live.last.heard, contains('[REDACTED]'));
  expect(r.live.last.state, SentenceState.notTranslated);
  final traces = r.record.traces;
  for (final event in ['warm_up', 'translate_request']) {
    expect(traces.any((t) => t['event'] == event && '${t['error']}'.contains('[REDACTED]')), isTrue);
  }
  r.http.handler = (_) => answer(401, [_fault]);
  speak();
  expect(r.s.refusal?.text, contains('401'));
  r.stop();
  _checkPrivacy(r);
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
