import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/audio/mixer.dart';
import 'package:live_translator_2/config/keys.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/audio_decision.dart';
import 'package:live_translator_2/pipeline/bilingual.dart';
import 'package:live_translator_2/pipeline/clock.dart';
import 'package:live_translator_2/pipeline/figures.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/speaker_id.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/translation.dart';
import 'package:live_translator_2/pipeline/turns.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import 'package:live_translator_2/providers/alibaba/qwen_asr_flash.dart';
import 'package:live_translator_2/providers/alibaba/qwen_fallback.dart';
import 'package:live_translator_2/providers/alibaba/qwen_live_set.dart';
import 'package:live_translator_2/providers/openrouter/clef_decision.dart';
import 'package:live_translator_2/providers/openrouter/openrouter_set.dart';
import 'package:live_translator_2/providers/openrouter/utterance_segmenter.dart';
import 'package:live_translator_2/providers/speech_to_speech.dart';
import 'package:live_translator_2/providers/transport.dart';
import 'package:live_translator_2/store/export.dart' show renderMarkdown;
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/ui/turn_presentation.dart';

import 'fakes/call_check.dart' show runPlan;
import 'fakes/call_plan.dart';
import 'fakes/fake_wire.dart';
import 'fakes/harness.dart' show FakeAudio, FakeClock, FakeMic, MemoryJournal;
import 'fakes/json_map.dart';

const _key = 'fixture-private-credential';
const _endpoint = AlibabaEndpoint(_key);
const _mixed = 'Can we meet at three? 可以啊，没问题。';
const _reverse = '我觉得这个方案不错。 What do you think about the price?';
const _clean = 'I am ready now 我们现在出发吧';
const _directions = 'Is it far? 不远，走路五分钟就到了。';

Uint8List _pcm(int ms, [int level = 1800]) {
  final data = ByteData(ms * 32);
  for (var i = 0; i < data.lengthInBytes; i += 2) { data.setInt16(i, level, Endian.little); }
  return data.buffer.asUint8List();
}

WireResponse _asr(String text) => answer(200, [jsonEncode({'choices': [{'message': {'content': text}}]})]);
WireResponse _mt(String text, {int ms = 0}) => answer(200, [
  'data: {"choices":[{"delta":{"content":"$text"},"finish_reason":"stop"}]}\n\n',
  'data: {"usage":{"prompt_tokens":100,"completion_tokens":20}}\n\ndata: [DONE]\n\n',
], first: Duration(milliseconds: ms));

void _stock(FakeSocket socket) {
  socket.onJson = (s, event) {
    if (event['type'] == 'session.update') s.serve({'type': 'session.updated'});
    if (event['type'] == 'input_text_buffer.commit') {
      s.serve({'type': 'response.audio.delta', 'delta': base64Encode(Uint8List(4800))});
      s.serve({'type': 'response.done'});
    }
  };
}

class _Inbox implements RecognizerConnection {
  final input = StreamController<RecognizerEvent>();
  @override
  Stream<RecognizerEvent> get events => input.stream;
  @override
  void send(MicFrame frame) {}
  @override
  void commit() {}
  @override
  Future<void> close() async { unawaited(input.close()); }
}

// Inject live finals while keeping the actual Qwen recovery, HTTP, stock voice and price adapters.
class _Live extends QwenLiveSet {
  _Live(FakeHttp http, FakeSockets wire) : super(_endpoint, http: http, open: wire.open,
      voicePolicy: const VoicePolicy(cloneSelfEnToZh: true, selfVoiceId: 'enrolled', otherSpeakerConsent: true));
  final inbox = _Inbox();
  @override
  Future<RecognizerConnection> connect({required int firstSample}) async => inbox;
  @override
  void stopDraining() { unawaited(inbox.close()); }
}

class _Decision implements AudioDecision {
  _Decision(this.judge);
  final Future<AudioJudgment?> Function() judge;
  final hints = <String?>[];
  bool released = false;
  @override
  Future<AudioJudgment?> classify(Uint8List pcm16k, {String? transcriptHint, Future<void>? cancelled}) {
    hints.add(transcriptHint);
    unawaited(cancelled?.then((_) => released = true));
    return judge();
  }
}

class _VoiceId implements SpeakerEmbedder {
  final clips = <int>[];
  @override
  Future<SpeakerCue> extract(Uint8List pcm16k) async {
    final ms = pcm16k.length ~/ 32;
    clips.add(ms);
    return SpeakerCue(embedding: const [1, 0], voicedMs: ms);
  }
}

class _Pending extends FakeHttp implements CancellableWireHttp {
  _Pending() : super((_) => throw StateError('unexpected POST'));
  int started = 0, cancelledCount = 0;
  @override
  Future<WireResponse> post(Uri url, Map<String, String> headers, String body, {Future<void>? cancelled}) async {
    started++;
    await cancelled!;
    cancelledCount++;
    throw StateError(_key);
  }
}

class _Run {
  _Run(this.time, {String zh = '', String auto = '안녕하세요', FakeHttp? client, bool quiet = false,
      AudioDecision decision = const NoopAudioDecision(), DirectionFilter filter = DirectionFilter.both,
      bool silent = false, SpeakerEmbedder? embedder}) {
    final clock = FakeClock(time);
    http = client ?? FakeHttp((r) {
      if (r.json['model'] == 'qwen3-asr-flash') {
        return _asr((r.json['asr_options'] as JsonMap)['language'] == 'zh' ? zh : auto);
      }
      return _mt((r.json['translation_options'] as JsonMap)['target_lang'] == 'English' ? 'Hello' : '你好');
    });
    live = _Live(http, wire);
    final sink = MixerSink(backend: FakeAudio(clock))..open(split: EarSplit.zhLeft);
    session = Session(clock: clock, mic: FakeMic()..silenced = quiet, recognizer: live, translator: live.translator,
        voice: silent ? const SilentVoice() : live.voice, prices: live.prices, deadlines: live.deadlines,
        speedups: live.speedups, sink: sink, journal: log, directionFilter: filter, audioDecision: decision,
        speakerEmbedder: embedder);
    unawaited(session.start());
    tick(1000);
  }

  final FakeAsync time;
  final log = MemoryJournal();
  final wire = FakeSockets()..onOpen = _stock;
  late final FakeHttp http;
  late final _Live live;
  late final Session session;
  List<Sentence> get sentences => session.book.turns.expand((t) => t.sentences).toList();
  Iterable<FakeRequest> get mt => http.requests.where((r) => r.json['model'] == 'qwen-mt-flash');
  Iterable<String> get spoken => wire.opened.expand((s) => s.sent('input_text_buffer.append'))
      .map((e) => e['text'] as String);

  void hear(String text, {int start = 0, int end = 12800, BoundTurn? turn, bool plain = false}) {
    final f = FinalSentence(text, startSample: start, endSample: end, usage: const Usage(inputTokens: 7));
    live.inbox.input.add(plain ? f : LiveFinal(f, const {Lang.zh}, null, turn: turn));
    tick();
  }

  void tick([int ms = 0]) => time.elapse(Duration(milliseconds: ms));
  void stop() {
    unawaited(session.stop());
    tick(3500);
    unawaited(live.close());
    tick();
    expect(log.finished, isTrue);
    expect(time.pendingTimers, isEmpty);
  }
}

// End one clip on the segmenter's 700 ms silence threshold. Both re-hearings start at this instant.
Session _startOpenRouter(FakeAsync time, OpenRouterSet set, MemoryJournal log) {
  final clock = FakeClock(time), mic = FakeMic(gain: 3);
  final sink = MixerSink(backend: FakeAudio(clock))..open(split: EarSplit.zhLeft);
  final session = Session(clock: clock, mic: mic, recognizer: set.recognizer, translator: set.translator,
      voice: set.voice, deadlines: set.deadlines, speedups: set.speedups, sink: sink, journal: log, mode: 'replay');
  unawaited(session.start());
  time.elapse(const Duration(milliseconds: 800));
  mic.silenced = true;
  time.elapse(const Duration(milliseconds: 700));
  return session;
}

void main() {
  test('MT uses one message and only matching terms, stock voices use bounded whole 24 kHz samples', () async {
    final http = FakeHttp((_) => _mt('Hello')), wire = FakeSockets()..onOpen = _stock;
    final fallback = QwenFallbackRenderer(_endpoint, http, open: wire.open);
    const request = TranslationRequest(text: '안녕하세요', from: Lang.zh, context: [], glossary: {'hello': '你好'});
    final result = await fallback.translateFallback(request, sourceLangOverride: 'Korean').last;
    expect((result.text, result.usage?.inputTokens, result.usage?.outputTokens), ('Hello', 100, 20));
    expect(http.requests.single.json, {
      'model': 'qwen-mt-flash', 'messages': [{'role': 'user', 'content': '안녕하세요'}],
      'stream': true, 'stream_options': {'include_usage': true},
      'translation_options': {'source_lang': 'Korean', 'target_lang': 'English'},
    });
    await fallback.translateFallback(const TranslationRequest(text: 'A taxi', from: Lang.en, context: [],
        glossary: {'Taxi': '出租车', 'bus': '巴士'})).drain<void>();
    expect(http.requests.last.json['translation_options'], {
      'source_lang': 'English', 'target_lang': 'Chinese', 'terms': [{'source': 'Taxi', 'target': '出租车'}],
    });
    expect(wire.opened, isEmpty);
    for (final (target, name, language) in [(Lang.en, 'Cherry', 'English'), (Lang.zh, 'Ethan', 'Chinese')]) {
      final audio = await fallback.speakFallback('test', target).where((c) => c.isNotEmpty).single;
      expect(audio.length, 4800);
      expect(wire.last.url.queryParameters['model'], 'qwen3-tts-flash-realtime');
      expect(wire.last.sent('session.update').single['session'], {
        'voice': name, 'mode': 'commit', 'language_type': language, 'response_format': 'pcm', 'sample_rate': 24000,
      });
    }
    await fallback.closeFallback();
    expect(wire.opened.every((s) => s.closedByClient), isTrue);
  });

  test('fallback bills sentence and call separately from realtime tokens', () => fakeAsync((a) {
    final c = _Run(a), prices = c.live.prices, s = StageUsage();
    final meter = UsageMeter(prices, SampleClock(FakeClock(a)), realtimeTotals: true);
    meter.fallbackTranslation(s, 1, const Usage(inputTokens: 1000000, outputTokens: 1000000));
    meter.fallbackVoice(s, '好A');
    for (final row in [s, meter.totals]) {
      expect(row.costCny(prices), closeTo(2.6503, 1e-10));
      expect((row.translate.isEmpty, row.voice.isEmpty), (true, true));
      expect((row.fallbackTranslateRequests, row.fallbackVoiceRequests, row.fallbackVoice.characters), (1, 1, 3));
      expect(row.toJson()['fallback_mt_input_tokens'], 1000000);
      expect(row.toJson()['fallback_tts_chars'], 3);
    }
    expect(meter.sentenceFields(s)['cost_cny'], 2.6503);
    expect(meter.callFields(0, 1000)['cost_cny'], 2.6503);
    expect(StageUsage().toJson().keys.where((k) => k.startsWith('fallback')), isEmpty);
    c.stop();
  }));

  test('auto ASR omits pin, accepts blank and redacts transport errors', () async {
    final http = FakeHttp((_) => _asr('  '));
    final asr = QwenAsrFlash(_endpoint, http);
    expect(await asr.rehearAuto(_pcm(400)), '');
    expect(http.requests.single.json['asr_options'], {'enable_itn': true});
    http.handler = (_) => throw StateError('failed $_key');
    await expectLater(asr.rehearAuto(_pcm(400)), throwsA(predicate((e) => !'$e'.contains(_key))));
    http.handler = (_) => throw ProviderError(_key, code: _key);
    await expectLater(asr.rehearAuto(_pcm(400)), throwsA(predicate((e) => !'$e'.contains(_key))));
  });

  test('Korean hints include labels, isolated replies and sound-tagged replies', () {
    expect(isKoreanHint('ok', label: 'ko-KR'), isTrue);
    for (final text in ['네', '응', '예', '아', '어', '야', '뭐', '왜', '좀', '[noise] 네', '응!']) {
      expect(isKoreanHint(text), isTrue, reason: text);
      final d = decideLanguage(text, fallback: Lang.en);
      expect((d.verdict, d.reason), (Verdict.offPair, 'Korean script'));
    }
    for (final text in ['응 yes', '你好네', '한', '[네]']) { expect(isKoreanHint(text), isFalse); }
    expect(Lang.values, [Lang.en, Lang.zh]);
  });

  test('Korean recovery resolves ties without changing speaker or treating noise as English', () {
    expect(resolveKoreanRecovery('准备好了', 'Ready now')?.reason, 'mandarin_rescued');
    expect(resolveKoreanRecovery('准备好了', '안녕')?.detectedLang, isNull);
    expect(resolveKoreanRecovery('你好', '안녕하세요')?.detectedLang, 'ko');
    expect(resolveKoreanRecovery('네', '응')?.text, '응');
    expect(resolveKoreanRecovery(null, '네')?.lang, Lang.zh);
    expect(resolveKoreanRecovery('准备好了', '네', audio: const AudioJudgment(languageHint: 'ko'))?.detectedLang, 'ko');
    expect(resolveKoreanRecovery('准备好了', '没有', audio: const AudioJudgment(languageHint: 'ko'))?.text, '准备好了');
    expect(resolveKoreanRecovery('Wait here', null)?.reason, 'english_rescued');
    expect(resolveKoreanRecovery(null, 'Please stop')?.lang, Lang.en);
    expect(resolveKoreanRecovery(null, '[noise]'), isNull);
    expect(resolveKoreanRecovery('안녕', 'ありがとう'), isNull);
    expect(resolveKoreanRecovery('准备好了', '안녕', audio: const AudioJudgment(musicProb: .85, speechProb: .2)), isNull);
  });

  test('pinned Mandarin and auto run concurrently and reuse the partner reply', () => fakeAsync((a) {
    final answers = <Completer<WireResponse>>[], http = FakeHttp((_) {
      answers.add(Completer<WireResponse>());
      return answers.last.future;
    });
    final c = _Run(a, client: http);
    final turn = LiveTurnChannel()..addText('Ready')..addAudio(Uint8List(4800))..close();
    c.hear('안녕하세요', turn: turn);
    expect(http.requests.map((r) => (r.json['asr_options'] as JsonMap)['language']), ['zh', null]);
    answers.last.complete(_asr('Ready'));
    c.tick();
    expect(c.sentences.single.state, SentenceState.rehearing);
    answers.first.complete(_asr('准备好了'));
    c.tick(200);
    final s = c.sentences.single;
    expect((s.heard, s.lang, s.detectedLang, s.reheard), ('准备好了', Lang.zh, null, true));
    expect((s.translation, s.state, s.usage.rehear.audioMs), ('Ready', SentenceState.played, 1600));
    expect(c.mt, isEmpty);
    expect(c.wire.opened, isEmpty);
    c.stop();
  }));

  for (final (zh, expected) in [('准备好了', '准备好了'), ('', '안녕')]) {
    test('re-heard $expected gets a speaker without losing the earlier overlap judgment', () => fakeAsync((a) {
      final decision = _Decision(() async => const AudioJudgment(overlapProb: .85)), voice = _VoiceId();
      final c = _Run(a, zh: zh, auto: '안녕', decision: decision, embedder: voice, silent: true);
      c.hear('안녕');
      final s = c.sentences.single;
      expect((s.heard, s.reheard, s.speakerLabel, s.overlapFlag), (expected, true, 'Speaker A', true));
      expect(voice.clips, [800]);
      c.stop();
      final row = c.log.record.sentences.single;
      expect((row['speaker_id'], row['overlap']), ('spk_1', true));
      expect(c.log.rows.where((r) => r['overlap'] == true), hasLength(1));
    }));
  }

  test('a rejected re-hearing leaves its named Mandarin neighbor without training on the rejection', () {
    fakeAsync((a) {
      final voice = _VoiceId(), c = _Run(a, auto: '', embedder: voice, silent: true);
      c.hear('准备好了。');
      c.tick(1000);
      c.hear('안녕', start: 16000, end: 28800);
      expect(c.sentences.last.reason, 'off_pair');
      expect(voice.clips, [800]);
      expect(c.session.book.turns.map((t) => t.speakerLabel), ['Speaker A', null]);
      c.stop();
      expect(c.log.record.sentences.map((r) => r['turn_id']), ['t1', 't2']);
    });
  });

  test('genuine Korean uses English stock fallback and survives journal folding', () => fakeAsync((a) {
    final c = _Run(a, zh: '你好');
    c.hear('안녕하세요');
    c.tick(200);
    final s = c.sentences.single, t = c.session.book.turns.single;
    expect((s.lang, s.heard, s.detectedLang, s.translation), (Lang.zh, '안녕하세요', 'ko', 'Hello'));
    expect(t.tags.singleWhere((tag) => tag.label == '한국어').warning, isFalse);
    expect(c.mt.single.json['translation_options'], {'source_lang': 'Korean', 'target_lang': 'English'});
    expect(c.spoken, ['Hello']);
    expect(s.state, SentenceState.played);
    c.stop();
    final record = c.log.record;
    expect(record.sentences.single['detected_lang'], 'ko');
    expect(record.sentences.single['decision'], 'korean_confirmed');
    // 1.6 seconds * .00022 + 100 * .7e-6 + 20 * 1.95e-6 + 5 / 10000.
    expect(record.sentences.single['cost_cny'], .000961);
    expect(record.end!['cost_cny'], .000961);
  }));

  test('confirmed Korean can reuse an intact live English reply', () => fakeAsync((a) {
    final c = _Run(a);
    c.hear('안녕하세요', turn: LiveTurnChannel()..addText('Welcome')..addAudio(Uint8List(4800))..close());
    c.tick(300);
    final s = c.sentences.single;
    expect((s.detectedLang, s.translation, s.state), ('ko', 'Welcome', SentenceState.played));
    expect(c.mt, isEmpty);
    expect(c.spoken, isEmpty);
    c.stop();
  }));

  test('Korean amounts never get a mismatch or pending mark on the card or in History', () => fakeAsync((a) {
    const heard = '3만 원이에요', english = "It's 30,000 won.";
    final c = _Run(a, auto: heard);
    c.hear(heard, turn: LiveTurnChannel()..addText(english)..addAudio(Uint8List(4800))..close());
    c.tick(300);
    final turn = c.session.book.turns.single, s = turn.sentences.single;
    expect((s.detectedLang, s.heard, s.translation), ('ko', heard, english));
    expect(s.figures, isNull);
    expect(s.hasFigures, isFalse);
    expect(turn.marks, contains(TurnMark.korean));
    expect(turn.marks, isNot(contains(TurnMark.figures)));
    expect(turn.marks, isNot(contains(TurnMark.pending)));
    c.stop();
    final record = c.log.record, row = record.sentences.single;
    expect(row['detected_lang'], 'ko');
    expect(row['figures'], isNull);
    expect(figureMark(row), isNull);
    expect(renderMarkdown(record), isNot(anyOf(contains('Figures differ'), contains('figures pending'))));
    // Older journals may already contain the false mismatch.
    expect(figureMark({...row, 'figures': {'verdict': 'differ'}}), isNull);
  }));

  test('a failed stock connection retries once before PCM and bills only fallback attempts', () => fakeAsync((a) {
    final c = _Run(a, auto: '네');
    c.wire.failNext = 1;
    c.hear('네');
    c.tick(300);
    final s = c.sentences.single;
    expect((s.usage.fallbackVoiceRequests, s.usage.voiceRequests, s.state), (2, 0, SentenceState.played));
    expect(c.spoken, ['Hello']);
    c.stop();
  }));

  test('timeout and Stop each close a stock connection still waiting for its first chunk', () => fakeAsync((a) {
    final c = _Run(a, auto: '네');
    c.wire.onOpen = (_) {};
    c.hear('네');
    expect(c.wire.opened.single.closedByClient, isFalse);
    c.tick(6000);
    expect(c.wire.opened.map((socket) => socket.closedByClient), [true, false]);
    unawaited(c.session.stop());
    c.tick();
    expect(c.wire.last.closedByClient, isTrue);
    c.stop();
  }));

  test('no duplicate render when the bound turn already played PCM before failing', () => fakeAsync((a) {
    final c = _Run(a);
    final turn = LiveTurnChannel()..addAudio(Uint8List(4800));
    c.hear('안녕하세요', turn: turn);
    expect(c.sentences.single.firstAudioMs, isNotNull);
    turn.fail(StateError('missing transcript'));
    c.tick(200);
    expect(c.mt, isEmpty);
    expect(c.wire.opened, isEmpty);
    c.stop();
  }));

  for (final audioFirst in [true, false]) {
    test('empty peer falls back exactly once, audio closed first $audioFirst', () => fakeAsync((a) {
      final c = _Run(a, auto: '네'), turn = LiveTurnChannel();
      c.hear('네', end: 6400, turn: turn);
      if (audioFirst) { turn.completeAudio(); c.tick(); }
      turn.close();
      c.tick(300);
      expect(c.mt, hasLength(1));
      expect(c.spoken, ['Hello']);
      expect((c.sentences.single.translation, c.sentences.single.state), ('Hello', SentenceState.played));
      expect(c.session.inFlight, 0);
      c.stop();
    }));
  }

  test('normal live failures do not start fallback', () => fakeAsync((a) {
    final c = _Run(a);
    c.hear('Good morning', turn: LiveTurnChannel()..close());
    expect(c.sentences.single.state, SentenceState.notTranslated);
    expect(c.http.requests, isEmpty);
    c.stop();
  }));

  for (final quiet in [true, false]) {
    test('short or unvoiced Korean avoids all requests, quiet $quiet', () => fakeAsync((a) {
      final decision = _Decision(() async => null), c = _Run(a, quiet: quiet, decision: decision);
      c.hear('응', end: quiet ? 12800 : 6399, plain: true);
      expect(c.sentences.single.reason, 'off_pair');
      expect(c.http.requests, isEmpty);
      expect(decision.hints, isEmpty);
      c.stop();
    }));
  }

  test('direction is checked again after Korean confirmation', () => fakeAsync((a) {
    final voice = _VoiceId(), c = _Run(a, embedder: voice);
    c.live.inbox.input.add(const FinalSentence('네', startSample: 0, endSample: 8000));
    scheduleMicrotask(() => c.session.setDirectionFilter(DirectionFilter.you));
    c.tick();
    expect(c.sentences.single.reason, 'direction_filter');
    expect(c.sentences.single.speakerChecked, isTrue);
    expect(voice.clips, isEmpty);
    expect(c.mt, isEmpty);
    c.stop();
  }));

  test('classifier can settle a tie or reject hallucinated lyrics', () => fakeAsync((a) {
    for (final music in [false, true]) {
      final decision = _Decision(() async => AudioJudgment(languageHint: 'ko', musicProb: music ? .92 : 0,
          speechProb: .1));
      final c = _Run(a, decision: decision, zh: '准备好了', auto: '응');
      c.hear('응');
      expect(decision.hints, ['응']);
      expect(decision.released, isTrue);
      expect(c.sentences.single.detectedLang, music ? isNull : 'ko');
      expect(c.sentences.single.reason, music ? 'off_pair' : null);
      expect(c.mt.length, music ? 0 : 1);
      c.stop();
    }
  }));

  test('the optional classifier cannot strand a card, even on synchronous failures', () => fakeAsync((a) {
    for (final slow in [true, false]) {
      final decision = _Decision(() => slow ? Completer<AudioJudgment?>().future : throw StateError('offline'));
      final c = _Run(a, decision: decision, silent: true);
      c.hear('네');
      if (slow) {
        c.tick(599);
        expect(c.mt, isEmpty);
        c.tick(1);
      }
      expect(c.sentences.single.translation, 'Hello');
      expect(c.wire.opened, isEmpty);
      expect(decision.released, isTrue);
      c.stop();
    }
  }));

  for (final stop in [true, false]) {
    test('both ASR tokens cancel at Stop or their first deadline, stop $stop', () => fakeAsync((a) {
      final http = _Pending(), voice = _VoiceId(), c = _Run(a, client: http, embedder: voice);
      c.hear('안녕');
      expect(http.started, 2);
      if (stop) {
        unawaited(c.session.stop());
      } else {
        c.tick(2999);
        expect(http.cancelledCount, 0);
        c.tick(1);
        expect(c.sentences.single.reason, 'off_pair');
      }
      c.stop();
      expect((http.started, http.cancelledCount), (2, 2));
      expect(c.sentences.single.speakerChecked, isTrue);
      expect(voice.clips, isEmpty);
    }));
  }

  test('exact dance sequences pair in either direction and leave other figures intact', () {
    for (final (packed, beats) in [('五六七八', 'five, six, seven, eight'), ('一二三四', '1, 2, 3, 4'),
        ('二二三四', '2 2 3 4'), ('12345678', '1 2 3 4 5 6 7 8'), ('五六七八', 'five; six; seven; eight'),
        ('98元，五六七八', '98 yuan, 5 6 7 8')]) {
      expect(checkFigures(packed, beats).differ, isFalse, reason: beats);
      expect(checkFigures(beats, packed).differ, isFalse, reason: beats);
    }
    for (final (packed, beats) in [('五六七八', 'five, six, seven, nine'), ('1234', '1, 2, 3, 5'),
        ('5678', '5 7 6 8'), ('5678', '5 6 9 7 8'), ('5678', '5 6 7 8 boxes'), ('5678', '5 6 7 8%'),
        ('5678元', '5 6 7 8'), ('-5678', '5 6 7 8'), ('5678', '5 6 7 8th'), ('5678', '5 6 7 8 kg'),
        ('+ 5678', '5 6 7 8'), ('5678', '5 6 + 7 8'), ('5678.0', '5 6 7 8'),
        ('5678', '5 6 7 8 9'), ('5678.5', '5 6 7 8'), ('506', '5 0 6'), ('123456789', '1 2 3 4 5 6 7 8 9')]) {
      expect(checkFigures(packed, beats).differ, isTrue, reason: '$packed / $beats');
    }
  });

  test('beats are neutral only with Han', () {
    for (final text in ['好，five six seven eight', '走 one two three four', '来 FIVE and SIX']) {
      expect(decideLanguage(text, label: 'en').lang, Lang.zh);
    }
    expect(decideLanguage('five six seven eight').lang, Lang.en);
  });

  for (final (text, lang) in [('这个动作 step turn five six seven eight 回来', Lang.zh),
      ('我要买 Microsoft Surface 电脑', Lang.zh), ('Please call 王小明 tomorrow morning.', Lang.en),
      ('我觉得 we should do it', Lang.zh), ('我认为 it is too expensive', Lang.zh),
      ("但是我觉得，it's too expensive.", Lang.zh),
      ('我个人觉得 we should do it', Lang.zh), ('我认为 it is too late', Lang.zh),
      ('这个做 step turn', Lang.zh), ('好，five six seven eight', Lang.zh)]) {
    test('keep one $lang card for $text', () => fakeAsync((a) {
      expect(splitBilingualTurn(text), [(text: text, lang: lang)]);
      final c = _Run(a);
      c.hear(text, turn: LiveTurnChannel()..addText('live')..close());
      expect((c.sentences.single.lang, c.sentences.single.translation), (lang, 'live'));
      expect(c.mt, isEmpty);
      c.stop();
    }));
  }

  test('glossary, acronyms, technical terms, short surrounds and unpunctuated inserts stay intact', () {
    for (final text in ['请看 API key', '请看看 API key SDK', '请看看 step turn pivot',
        '请看看 New York City check', '先做这个 please check the music 然后回来',
        'Please call me 王小明 tomorrow after we arrive.', '可以。 Are we ready?',
        '没事没事 no no no okay', '太好了。 Can can CAN we?', '太好了。 We can API X a five',
        '太好了。 We can New York City', '太好了。 We need the price', '太好了。 Check with the manager',
        '太好了 Boxes are ready.', '太好了，Boxes are ready?', 'Boxes are ready 我们走吧。']) {
      expect(splitBilingualTurn(text, glossary: const {'New York City': '纽约'}), hasLength(1), reason: text);
    }
    expect(splitBilingualTurn('Are we ready? 我们出发吧。 Please follow me.'), hasLength(3));
    expect(splitBilingualTurn('Can we pay 3.50? 当然可以。').first.text, 'Can we pay 3.50?');
  });

  test('a script change needs five Han without punctuation, three with it, and no unfinished opener', () {
    for (final text in ['I am ready now 我们走吧', '我们走吧 I am ready now', 'I am ready now 可以啊']) {
      expect(splitBilingualTurn(text), hasLength(1), reason: text);
    }
    for (final opener in ['觉得', '认为', '感觉', '希望', '知道', '听说', '因为', '所以', '如果', '虽然',
        '但是', '不过', '其实', '然后', '而且']) {
      for (final text in ['他说他$opener we should do it', '他说他$opener，we should do it.']) {
        expect(splitBilingualTurn(text), [(text: text, lang: Lang.zh)], reason: text);
      }
    }
    for (final text in [_clean, _reverse, _mixed, '可以啊。 I am ready now', 'I am ready now? 可以啊',
        '我觉得。 We should do it.', 'I am ready now 我们出发吧']) {
      expect(splitBilingualTurn(text), hasLength(2), reason: text);
    }
  });

  test('a comma after a Mandarin opener needs a capital and four distinct non-count words', () {
    for (final comma in ['，', ',']) {
      for (final reply in ['we should do it.', "It's too expensive.", 'Can we go go one two?']) {
        final text = '但是我觉得$comma $reply';
        expect(splitBilingualTurn(text), [(text: text, lang: Lang.zh)], reason: text);
      }
      expect(splitBilingualTurn('我也这么觉得$comma We should do it.'), hasLength(2));
      expect(splitBilingualTurn('我也这么觉得${comma}Okay let me check the map.'), [
        (text: '我也这么觉得$comma', lang: Lang.zh),
        (text: 'Okay let me check the map.', lang: Lang.en),
      ]);
    }
    const joined = '我也这么觉得 we should do it';
    expect(splitBilingualTurn(joined), [(text: joined, lang: Lang.zh)]);
    expect(splitBilingualTurn('我觉得，Okay let me check the map.'), hasLength(1));
  });

  test('the script boundary can be punctuated on either side, and contractions count as one word', () {
    for (final text in ['Boxes are ready; 我们走吧', '我们走吧。 Boxes are ready', 'I am ready 我们出发吧',
        '我们出发吧 i am ready', "I'm ready now 我们出发吧", '我们出发吧 You’re ready now',
        "We can't wait 我们出发吧", '我们出发吧 Let’s leave now', '我们走吧。 Don’t go yet']) {
      expect(splitBilingualTurn(text), hasLength(2), reason: text);
    }
    expect(splitBilingualTurn("I'm ready 我们出发吧"), hasLength(1));
    expect(splitBilingualTurn("I'm I’m ready 我们出发吧"), hasLength(1));
    expect(splitBilingualTurn('Boxes are ready; 我们走吧； Prices have changed.'), hasLength(3));
  });

  test('plain silent finals also split with a single recognition charge', () => fakeAsync((a) {
    final c = _Run(a, silent: true);
    c.hear(_mixed, plain: true);
    expect(c.sentences.map((s) => s.translation), ['你好', 'Hello']);
    expect(c.sentences.map((s) => s.usage.asr.inputTokens), [7, 0]);
    expect(c.spoken, isEmpty);
    c.stop();
  }));

  test('the first surviving clause takes the recognition charge when the first is an echo', () => fakeAsync((a) {
    final c = _Run(a);
    c.hear('几点见面？', turn: LiveTurnChannel()..addText('Can we meet at three?')..addAudio(Uint8List(4800))..close());
    c.tick(800);
    c.hear(_mixed, start: 16000, end: 28800);
    c.tick(200);
    expect(c.sentences.map((s) => s.heard), ['几点见面？', '可以啊，没问题。']);
    expect(c.sentences.map((s) => s.usage.asr.inputTokens), [7, 7]);
    expect(c.sentences.last.usage.asr.audioMs, 1000);
    c.stop();
  }));

  test('spoken units set the cut with steady speech, silence or an incomplete ring slice', () {
    final parts = splitBilingualTurn(_reverse);
    for (final pcm in [_pcm(4500), _pcm(4500, 0), Uint8List(0)]) {
      final cuts = splitBilingualCuts(parts, 16000, 88000, pcm);
      expect(cuts, [16000, 51122, 88000]); // 20/41 of 72000 samples after the start.
    }
    // Three Han, three English words and one digit run, then three Han. All cuts use the original span.
    final three = splitBilingualTurn('可以啊。 I am ready 12345? 我可以。');
    expect(splitBilingualCuts(three, 100, 11150, Uint8List(0)), [100, 3100, 8150, 11150]);
    expect(splitBilingualCuts(three, 100, 103, Uint8List(0)), [100, 101, 102, 103]);
    expect(splitBilingualCuts(three, 100, 102, Uint8List(0)), [100, 102]);
  });

  test('History Heard cuts between the two tones at the center of the 2.0 to 2.3 second pause', () => fakeAsync((a) {
    final voice = _VoiceId(), c = _Run(a, silent: true, embedder: voice);
    const start = 16000, end = start + 72000;
    c.tick(4500);
    final data = ByteData(72000 * 2);
    for (var i = 0; i < 72000; i++) {
      if (i >= 32000 && i < 36800) continue;
      final hz = i < 32000 ? 440 : 660;
      data.setInt16(i * 2, (8000 * math.sin(2 * math.pi * hz * i / 16000)).round(), Endian.little);
    }
    c.session.ring.add(MicFrame(data.buffer.asUint8List(), start));
    c.hear(_reverse, start: start, end: end);
    c.stop();
    final rows = c.log.record.sentences;
    expect(rows.map((r) => r['lang']), ['zh', 'en']);
    final cut = rows.first['end_sample'] as int;
    expect(cut - start, inInclusiveRange(32000, 36800));
    expect(voice.clips, [(cut - start) ~/ 16, (end - cut) ~/ 16]);
    expect(cut - start, closeTo(34400, 320)); // The text estimate alone lands around 35122.
    expect((rows.first['start_sample'], rows.last['start_sample'], rows.last['end_sample']), (start, cut, end));
  }));

  test('the headset user and a quieter partner both count as speech around the 1.7 to 2.1 s gap', () {
    for (final level in [500, 200]) {
      final pcm = _pcm(3500, 2000)
        ..setRange(1700 * 32, 2100 * 32, _pcm(400, 30))
        ..setRange(2100 * 32, 3500 * 32, _pcm(1400, level));
      final cuts = splitBilingualCuts(splitBilingualTurn(_mixed), 0, 56000, pcm);
      expect(cuts[1], inInclusiveRange(27200, 33600), reason: 'partner level $level');
      // At 500 the quiet frames span 1720 to 2080 ms. At 200 the last mixed frame is quiet too.
      expect(cuts, [0, level == 500 ? 30400 : 30720, 56000]);
    }
  });

  test('a 320 ms gap in six seconds keeps the partner 12 dB below the first voice', () {
    final pcm = _pcm(6000, 2000)
      ..setRange(3200 * 32, 3520 * 32, _pcm(320, 20))
      ..setRange(3520 * 32, 6000 * 32, _pcm(2480, 500));
    final split = splitBilingualAudio(splitBilingualTurn(_reverse), 0, 96000, pcm);
    expect(split.acoustic, isTrue);
    expect(split.cuts, [0, 53760, 96000]); // Midpoint at 3360 ms.
  });

  test('a near-silent gap at the 2 s target beats a more distant gap of exact zeros', () {
    for (final level in [0, 1, 120]) {
      final pcm = _pcm(4100, 2000)
        ..fillRange(1200 * 32, 1440 * 32, 0)
        ..setRange(1960 * 32, 2040 * 32, _pcm(80, level));
      final split = splitBilingualAudio(splitBilingualTurn(_reverse), 0, 65600, pcm);
      expect(split.cuts, [0, 32000, 65600]);
      expect(split.acoustic, isTrue);
    }
  });

  test('an estimated split makes separate unlabelled cards and skips both voice extractions', () => fakeAsync((a) {
    final voice = _VoiceId(), c = _Run(a, silent: true, embedder: voice);
    c.hear('早上好。');
    c.tick(2000);
    final pcm = _pcm(2000);
    expect(splitBilingualAudio(splitBilingualTurn(_reverse), 16000, 48000, pcm).acoustic, isFalse);
    c.session.ring.add(MicFrame(pcm, 16000));
    c.hear(_reverse, start: 16000, end: 48000);
    expect(c.session.book.turns.map((t) => t.speakerLabel), ['Speaker A', null, null]);
    expect(c.sentences.skip(1).map((s) => s.speakerChecked), [true, true]);
    expect(voice.clips, [800]);
    c.stop();
    expect(c.log.record.sentences.map((r) => r['turn_id']), ['t1', 't2', 't3']);
  }));

  test('a noisy room at 300 still separates speakers at 2500 and 1200', () {
    final pcm = _pcm(3500, 2500)
      ..setRange(2000 * 32, 2400 * 32, _pcm(400, 300))
      ..setRange(2400 * 32, 3500 * 32, _pcm(1100, 1200));
    expect(splitBilingualCuts(splitBilingualTurn(_mixed), 0, 56000, pcm), [0, 35200, 56000]);
  });

  test('a silent turn gap beats a 120 ms consonant dip around the 2.58 s text estimate', () {
    final pcm = _pcm(5280, 2000)
      ..setRange(1950 * 32, 2250 * 32, _pcm(300, 25))
      ..setRange(2520 * 32, 2640 * 32, _pcm(120, 120));
    final cuts = splitBilingualCuts(splitBilingualTurn(_reverse), 0, 84480, pcm);
    expect(cuts[1], inInclusiveRange(31200, 36000));
  });

  test('the cut falls in the turn gap even when the first 240 ms are quieter', () {
    final pcm = _pcm(3650, 2000)
      ..setRange(0, 240 * 32, _pcm(240, 20))
      ..setRange(940 * 32, 1390 * 32, _pcm(450, 30));
    final cuts = splitBilingualCuts(splitBilingualTurn(_directions), 0, 58400, pcm);
    expect(cuts[1], inInclusiveRange(15040, 22240));
    expect(cuts, [0, 18560, 58400]); // The ten quiet frames run from 960 to 1360 ms.
  });

  test('a 40 ms closure near the target and a quieter 500 ms tail leave the cut in the turn gap', () {
    final pcm = _pcm(3650, 2000)
      ..setRange(880 * 32, 920 * 32, _pcm(40, 5))
      ..setRange(940 * 32, 1390 * 32, _pcm(450, 30))
      ..setRange(3150 * 32, 3650 * 32, _pcm(500, 10));
    final cuts = splitBilingualCuts(splitBilingualTurn(_directions), 0, 58400, pcm);
    expect(cuts[1], inInclusiveRange(15040, 22240));
    expect(cuts, [0, 18560, 58400]);
  });

  test('a late language change ignores the quieter tail within reach of the search', () {
    final parts = splitBilingualTurn('不远，走路五分钟就到了。 Is it far?');
    final pcm = _pcm(2500, 2000)
      ..setRange(1320 * 32, 1560 * 32, _pcm(240, 30))
      ..setRange(2000 * 32, 2500 * 32, _pcm(500, 10));
    expect(splitBilingualCuts(parts, 0, 40000, pcm), [0, 23040, 40000]);
  });

  test('without a sustained pause the estimate uses only active speech and keeps the clip endpoints', () {
    final parts = splitBilingualTurn(_reverse);
    final pcm = _pcm(4500, 2000)
      ..fillRange(0, 320 * 32, 0)
      ..fillRange(1600 * 32, 1640 * 32, 0)
      ..fillRange(4000 * 32, 4500 * 32, 0);
    // 9 Han and 7 English words put the boundary 20/41 of the way from sample 5120 to 64000.
    expect(splitBilingualCuts(parts, 1000, 73000, pcm), [1000, 34842, 73000]);
  });

  test('a pause needs two frames within the 25% median cap and a complete ring slice', () {
    final parts = splitBilingualTurn(_reverse);
    final clip = _pcm(4500, 2000);
    const estimate = [0, 35122, 72000]; // 9 Han and 7 English words.
    clip.setRange(51200, 53760, _pcm(80, 501));
    expect(splitBilingualCuts(parts, 0, 72000, clip), estimate);
    clip.setRange(51200, 52480, _pcm(40, 500));
    expect(splitBilingualCuts(parts, 0, 72000, clip), estimate);
    clip.setRange(52480, 53760, _pcm(40, 500));
    expect(splitBilingualCuts(parts, 0, 72000, clip), [0, 26240, 72000]);
    expect(splitBilingualCuts(parts, 0, 72000, Uint8List.sublistView(clip, 0, clip.length - 2)), estimate);
  });

  test('a pause must average at most 35% of the weaker local voice on either side', () {
    final parts = splitBilingualTurn(_reverse);
    for (final start in [1360, 1680]) {
      final pcm = _pcm(4500, 2000)
        ..setRange(start * 32, (start + 240) * 32, _pcm(240, 1000))
        ..setRange(1600 * 32, 1680 * 32, _pcm(80, 351));
      expect(splitBilingualCuts(parts, 0, 72000, pcm), [0, 35122, 72000]);
      pcm.setRange(1600 * 32, 1640 * 32, _pcm(40, 349)); // Two frames averaging exactly 350.
      expect(splitBilingualCuts(parts, 0, 72000, pcm), [0, 26240, 72000]);
    }
  });

  test('the pause search reaches 900 ms from the target', () {
    final parts = splitBilingualTurn(_reverse);
    final pcm = _pcm(4500, 2000)..fillRange(1200 * 32, 1280 * 32, 0);
    expect(splitBilingualCuts(parts, 0, 72000, pcm), [0, 35122, 72000]);
    pcm.fillRange(1320 * 32, 1400 * 32, 0);
    expect(splitBilingualCuts(parts, 0, 72000, pcm), [0, 21760, 72000]);
  });

  test('within a factor of two the nearer pause wins, then the longer pause on a tie', () {
    final parts = splitBilingualTurn(_reverse);
    // The target at 2195 ms lies in the longer pause, even though the shorter one's center is closer.
    final pcm = _pcm(4500, 2000)
      ..setRange(1960 * 32, 2120 * 32, _pcm(160, 15))
      ..setRange(2160 * 32, 2560 * 32, _pcm(400, 30));
    expect(splitBilingualCuts(parts, 0, 72000, pcm), [0, 37760, 72000]);
    // Both gaps are 240 ms from the 2 s target.
    final tied = _pcm(4100, 2000)
      ..fillRange(1600 * 32, 1760 * 32, 0)
      ..fillRange(2240 * 32, 2480 * 32, 0);
    expect(splitBilingualCuts(parts, 0, 65600, tied), [0, 37760, 65600]);
  });

  test('short clips restrict the search to 35% of speech and keep 120 ms on either side', () {
    final pcm = _pcm(2000, 2000)..fillRange(160 * 32, 240 * 32, 0);
    expect(splitBilingualCuts(splitBilingualTurn(_reverse), 0, 32000, pcm), [0, 15610, 32000]);
    pcm.fillRange(280 * 32, 360 * 32, 0);
    expect(splitBilingualCuts(splitBilingualTurn(_reverse), 0, 32000, pcm), [0, 5120, 32000]);
    final edges = _pcm(1000, 2000)
      ..fillRange(40 * 32, 120 * 32, 0)
      ..fillRange(880 * 32, 960 * 32, 0);
    final parts = splitBilingualTurn(_directions);
    expect(splitBilingualCuts(parts, 0, 16000, edges), [0, 4612, 16000]);
    expect(splitBilingualCuts(parts.reversed.toList(), 0, 16000, edges), [0, 11388, 16000]);
  });

  test('a single long pause in overlapping search bands belongs to only the nearer boundary', () {
    final parts = splitBilingualTurn('可以啊。 I am ready. 我可以。');
    final pcm = _pcm(3000, 2000)..fillRange(1280 * 32, 1680 * 32, 0);
    expect(splitBilingualCuts(parts, 0, 48000, pcm), [0, 23680, 33672, 48000]);
    expect(splitBilingualAudio(parts, 0, 48000, pcm).acoustic, isFalse);
  });

  test('adjacent cuts take separate pauses even when one is quieter and the search bands overlap', () {
    final parts = splitBilingualTurn('可以啊。 I am ready. 我可以。');
    final pcm = _pcm(3000, 2000);
    pcm.setRange(28800, 32000, _pcm(100, 300)); // 900 to 1000 ms.
    pcm.fillRange(60800, 64000, 0); // 1900 to 2000 ms.
    // The first 20 ms of each pause share a frame with speech. The quiet frames center at 960 and 1960 ms.
    expect(splitBilingualCuts(parts, 4000, 52000, pcm), [4000, 19360, 35360, 52000]);
    expect(splitBilingualAudio(parts, 4000, 52000, pcm).acoustic, isTrue);
  });

  for (final (text, first, second, lang) in [(_mixed, 'Can we meet at three?', '可以啊，没问题。', Lang.en),
      (_reverse, '我觉得这个方案不错。', 'What do you think about the price?', Lang.zh),
      ('我也这么觉得，Okay let me check the map.', '我也这么觉得，', 'Okay let me check the map.', Lang.zh),
      (_clean, 'I am ready now', '我们现在出发吧', Lang.en)]) {
    test('Both keeps card order and voices the faster second translation of $text immediately', () => fakeAsync((a) {
      final http = FakeHttp((r) {
        final clause = ((r.json['messages'] as List<Object?>).single as JsonMap)['content'];
        return clause == first ? _mt('first', ms: 100) : _mt('second');
      });
      final c = _Run(a, client: http);
      final blended = LiveTurnChannel()..addText('wrong')..addAudio(Uint8List(4800))..close();
      c.hear(text, start: 1600, turn: blended);
      c.tick(50);
      expect(c.sentences.first.translation, isNull);
      expect(c.sentences.last.firstAudioMs, isNotNull);
      expect(c.spoken, ['second']);
      c.tick(550);
      expect(c.session.book.turns.map((t) => t.lang), [lang, lang.other]);
      expect(c.sentences.map((s) => s.heard), [first, second]);
      expect(c.sentences.map((s) => s.translation), ['first', 'second']);
      expect(c.sentences.map((s) => s.state), everyElement(SentenceState.played));
      expect(c.spoken, ['second', 'first']);
      expect(c.sentences.map((s) => s.usage.asr.audioMs), [800, 0]);
      expect(c.sentences.map((s) => s.usage.asr.inputTokens), [7, 0]);
      expect(c.mt.map((r) => (r.json['translation_options'] as JsonMap)['source_lang']),
          lang == Lang.en ? ['English', 'Chinese'] : ['Chinese', 'English']);
      final rows = c.log.record.sentences;
      expect(rows.map((r) => r['split_bilingual']), [true, true]);
      final mid = rows.first['end_sample'] as int;
      expect(mid, inExclusiveRange(1600, 12800));
      if (text == _reverse) expect((mid - 1600) / 11200, inInclusiveRange(.45, .50));
      expect(rows.first['start_sample'], 1600);
      expect((rows.last['start_sample'], rows.last['end_sample']), (mid, 12800));
      c.stop();
    }));
  }

  for (final task in [false, true]) {
    test('the call checker matches adjacent split finals and each clause failure, task protocol $task', () {
      final plan = CallPlan.scripted()
        ..taskProtocol = task
        ..say(1000, _mixed, Lang.en, ms: 2000)
        ..say(4000, _reverse, Lang.zh, ms: 2400)
        ..say(8000, 'Thank you.', Lang.en, ms: 800)
        ..speech.add(const Planned(11000, 1200, 'Привет', 'ru', PieceKind.other))
        ..stopAtMs = 18000;
      plan.mt['Can we meet at three?'] = MtKind.failAll;
      plan.voice['What do you think about the price?'] = VoiceKind.failAll;
      plan.rehear['Привет'] = '';
      final run = runPlan(plan);
      expect(run.asr.heard.map((h) => h.text), [_mixed, _reverse, 'Thank you.', 'Привет']);
      final rows = run.room.journal.record.sentences;
      expect(rows.map((r) => r['state']),
          ['not_translated', 'played', 'played', 'text_only', 'played', 'not_translated']);
      expect(rows.last['reason'], 'off_pair');
      expect(run.violations, isEmpty);
    });
  }

  for (final filter in [DirectionFilter.you, DirectionFilter.them]) {
    test('no split in $filter', () => fakeAsync((a) {
      final c = _Run(a, filter: filter);
      c.hear(_mixed, turn: LiveTurnChannel()..addText('live')..close());
      expect(c.sentences.length, lessThanOrEqualTo(1));
      expect(c.mt, isEmpty);
      expect(c.log.record.sentences.any((s) => s['split_bilingual'] == true), isFalse);
      c.stop();
    }));
  }

  test('OpenRouter gives both Korean re-hearings 20 seconds for the main and backup models', () => fakeAsync((a) {
    var transcriptions = 0;
    final http = FakeHttp((r) {
      if (!r.url.path.endsWith('transcriptions')) return _mt('Hello');
      if (++transcriptions == 1) return answer(200, ['{"text":"안녕하세요","language":"ko"}']);
      // Both main requests time out at 10 s. Only the automatic backup answers, 1 ms before the limit.
      if (transcriptions <= 3 || r.json['language'] == 'zh') return Completer<WireResponse>().future;
      return answer(200, ['{"text":"안녕하세요"}'], first: const Duration(milliseconds: 9999));
    });
    final set = OpenRouterSet(const Keys(openrouterApiKey: _key), http: http), log = MemoryJournal();
    final c = _startOpenRouter(a, set, log);
    final s = c.book.turns.single.sentences.single;
    expect(transcriptions, 3);
    a.elapse(set.deadlines.rehear);
    expect(transcriptions, 5);
    expect(http.requests.skip(3).map((r) => r.json['model']), everyElement(isNot(set.recognizer.model)));
    expect(s.state, SentenceState.rehearing);
    a.elapse(set.deadlines.rehear);
    final pinned = log.traces('rehear_request').single, auto = log.traces('rehear_auto_request').single;
    expect((pinned['ms'], pinned['outcome'], pinned['attempts']), (20000, 'timeout', 1));
    expect((auto['ms'], auto['outcome'], auto['attempts']), (19999, 'ok', 1));
    expect((s.detectedLang, s.translation, s.state), ('ko', 'Hello', SentenceState.textOnly));
    expect(transcriptions, 5);
    unawaited(c.stop());
    a.elapse(const Duration(seconds: 2));
    set.close();
    expect(a.pendingTimers, isEmpty);
  }));

  test('OpenRouter recovers Korean, translates as Korean and stays text only', () => fakeAsync((a) {
    final http = FakeHttp((r) => r.url.path.endsWith('transcriptions')
        ? answer(200, [r.json['language'] == 'zh' ? '{"text":"你好"}' : '{"text":"안녕하세요","language":"ko"}'])
        : _mt('Hello'));
    final set = OpenRouterSet(const Keys(openrouterApiKey: _key), http: http), log = MemoryJournal();
    final c = _startOpenRouter(a, set, log);
    final messages = http.requests.last.json['messages'] as List<Object?>;
    expect((messages.first as JsonMap)['content'],
        allOf(contains('spoken in Korean'), contains('English translation')));
    final row = log.record.sentences.single;
    expect((row['detected_lang'], row['translated_text'], row['state']), ('ko', 'Hello', 'text_only'));
    unawaited(c.stop());
    a.elapse(const Duration(seconds: 2));
    set.close();
    expect(a.pendingTimers, isEmpty);
  }));

  test('short replies pass the RMS and continuity guards, spikes and weak speech do not', () {
    final clips = <Utterance>[], seg = UtteranceSegmenter(onUtterance: (u) => clips.add(u));
    expect(seg.minVoicedMs, 140);
    for (final ms in [140, 160, 220]) { seg..add(_pcm(ms))..add(_pcm(700, 0)); }
    seg..add(_pcm(40, 18000))..add(_pcm(700, 0))..add(_pcm(160, 350))..add(_pcm(700, 0));
    for (var i = 0; i < 4; i++) { seg..add(_pcm(40, 18000))..add(_pcm(20, 0)); }
    seg.flush();
    expect(clips.map((c) => c.voicedMs), [140, 160, 220]);
    UtteranceSegmenter(minVoicedMs: 240, onUtterance: clips.add)..add(_pcm(160))..flush();
    expect(clips, hasLength(3));
  });

  test('Clef uses typed questions and inline WAV, and reads the distribution from answers', () async {
    final http = FakeHttp((_) => answer(200, [jsonEncode({'answers': {
      'is_music_only': {'noul': .92}, 'has_overlapping_speakers': {'noul': .35},
      'spoken_language': {'choice': 'ko', 'probabilities': {'en': .03, 'ko': .9, 'zh': .06, 'other': .01}},
    }})]));
    final pcm = _pcm(500), decision = ClefOmniDecision.cloudflare(_key, http, accountId: 'fixture');
    final judgment = await decision.classify(pcm, transcriptHint: '네 $_key');
    expect(judgment?.musicProb, .92);
    expect(judgment?.speechProb, closeTo(.08, 1e-8));
    expect((judgment?.overlapProb, judgment?.languageHint), (.35, 'ko'));
    final request = http.requests.single, json = request.json;
    expect(request.url.path, '/client/v4/accounts/fixture/ai/run/@cf/cloudflare/clef-omni');
    expect(json['model'], 'clef-omni');
    expect(json['state'].toString(), contains('네'));
    expect(request.body, isNot(contains(_key)));
    final audio = (json['audio'] as List<Object?>).single as String;
    expect(audio, startsWith('data:audio/wav;base64,'));
    final wav = readWav(base64Decode(audio.split(',').last))!;
    expect(wav.sampleRate, 16000);
    expect(wav.pcm16, pcm);
    final q = (json['questions'] as JsonMap).cast<String, JsonMap>();
    expect(q['is_music_only']!['type'], 'noul');
    expect(q['has_overlapping_speakers']!['type'], 'noul');
    expect(q['spoken_language']!['type'], 'choice');
    expect((q['spoken_language']!['criteria'] as JsonMap).keys, ['en', 'zh', 'ko', 'other']);

    final viaRouter = await ClefOmniDecision(_key, http).classify(pcm, transcriptHint: '네');
    expect(viaRouter?.languageHint, 'ko');
    final router = http.requests.last;
    expect(router.url.path, '/api/alpha/decisions');
    expect(router.json['model'], 'cloudflare/clef-omni');
    expect((router.json['state'] as List<Object?>).last, {
      'type': 'input_audio', 'input_audio': {'data': audio.split(',').last, 'format': 'wav'},
    });
  });

  test('Clef fails open on HTTP errors, malformed answers and secret-bearing exceptions', () async {
    for (final http in [FakeHttp((_) => answer(500, [_key])), FakeHttp((_) => answer(200, ['{'])),
        FakeHttp((_) => answer(200, ['{"answers":{"is_music_only":{"noul":3}}}'])),
        FakeHttp((_) => throw StateError(_key))]) {
      expect(await ClefOmniDecision(_key, http).classify(_pcm(500)), isNull);
    }
  });

  for (final early in [false, true]) {
    test('Clef aborts pending headers on cancellation or exactly 600 ms, early $early', () => fakeAsync((a) {
      final http = _Pending(), token = Completer<void>();
      Object? value = 'waiting';
      unawaited(ClefOmniDecision(_key, http).classify(_pcm(500), cancelled: token.future).then((v) => value = v));
      a.elapse(const Duration(milliseconds: 599));
      expect((value, http.cancelledCount), ('waiting', 0));
      if (early) token.complete();
      a.elapse(Duration(milliseconds: early ? 0 : 1));
      expect((value, http.cancelledCount), (null, 1));
      expect(a.pendingTimers, isEmpty);
    }));
  }
}
