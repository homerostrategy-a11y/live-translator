/// A refusal of the account or its key is final (P1b-1 fix round, 7 Dec 2026). Each adapter reads the refusal as it
/// came over the wire that day (the fixtures, ids replaced) into an error with the vendor's code and message; the
/// recognizer stops reconnecting and the call ends; a translator's or voice's refusal is one line on the screen.
/// Every other error behaves as before. Fakes and fake time only: nothing reaches a provider or a speaker.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/config/paths.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/translation.dart';
import 'package:live_translator_2/pipeline/turns.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import 'package:live_translator_2/providers/alibaba/qwen_asr_flash.dart';
import '../tool/chain/qwen_asr_realtime.dart';
import '../tool/chain/qwen_chat.dart';
import '../tool/chain/qwen_mt.dart';
import '../tool/chain/qwen_tts_realtime.dart';
import 'package:live_translator_2/providers/transport.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/ui/app.dart';
import 'package:live_translator_2/ui/controller.dart';

import 'call_state_widget_test.dart' show TesterClock, noMicrophone, noOutput, noRecognizer;
import 'fakes/fake_wire.dart';
import 'fakes/harness.dart';

const String key = 'k3y-fake-0123456789abcdef';
const AlibabaEndpoint endpoint = AlibabaEndpoint(key);
const String denied = 'Access denied, please make sure your account is in good standing.';
const String deniedMore =
    '$denied For details, see: https://help.aliyun.com/zh/model-studio/error-code#overdue-payment';

class _NoRehear implements Rehearer {
  @override
  Future<String> rehear(Uint8List pcm16, {required Lang pinned}) async => '';
}

/// The error a stream ends with, on fake time.
Object? errorOf(FakeAsync async, Stream<Object?> s) {
  Object? error;
  s.listen((_) {}, onError: (Object e) => error = e);
  async.flushMicrotasks();
  return error;
}

TranslationRequest request(String text) =>
    TranslationRequest(text: text, from: Lang.en, context: const [], glossary: const {});

/// An error other than a refusal, as an HTTP 503 would give.
final StateError unavailable = StateError('HTTP 503 (fake)');

/// A translator or voice whose n-th request fails with the n-th of [fails], after its wait.
class _Failing implements Translator, Voice {
  _Failing(this.fails);

  final List<(Duration, Object)> fails;
  int calls = 0;

  /// A request let go before its end (the run ended) drops its error, as the adapters' answers do.
  Stream<Never> _fail() {
    final (wait, error) = fails[calls++];
    return Stream<Never>.fromFuture(Future<Never>.delayed(wait, () => throw error));
  }

  @override
  Stream<TranslationUpdate> translate(TranslationRequest request) => _fail();

  /// A voice clause as the fake voice gives it (on fake time an error that a controller adds and closes at once does
  /// not pass the voicing's `yield*` when it is listened to with cancelOnError; on real time it does).
  @override
  Stream<Uint8List> speak(String text, Lang lang) async* {
    final (wait, error) = fails[calls++];
    await Future<void>.delayed(wait);
    throw error;
  }
}

const Duration soon = Duration(milliseconds: 400), slow = Duration(seconds: 3);

void main() {
  group('Each adapter reads its refusal', () {
    test('qwen3-tts-flash-realtime: the bare refusal after session.created fails the clause with its text, not 1006',
        () {
      fakeAsync((async) {
        final lines = fixtureLines('qwen_tts_realtime_refused.jsonl');
        final sockets = FakeSockets()..onOpen = (s) => lines.forEach(s.serve);
        final tts = QwenTtsRealtime(endpoint, open: sockets.open);
        final error = errorOf(async, tts.speak('Are we meeting tomorrow?', Lang.zh));
        expect(error, isA<Refusal>());
        expect('$error', 'Arrearage: $denied');
        expect(sockets.last.closedByClient, isTrue);
        unawaited(tts.close());
        async.elapse(const Duration(seconds: 15));
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('qwen3-asr-flash-realtime: the bare refusal fails the connect as a Refusal', () {
      fakeAsync((async) {
        final lines = fixtureLines('qwen_asr_realtime_refused.jsonl');
        final sockets = FakeSockets()..onOpen = (s) => lines.forEach(s.serve);
        Object? error;
        unawaited(QwenAsrRealtime(endpoint, rehearer: _NoRehear(), open: sockets.open)
            .connect(firstSample: 0)
            .then<void>((_) {}, onError: (Object e) => error = e));
        async.flushMicrotasks();
        expect(error, isA<Refusal>());
        expect('$error', 'Arrearage: $denied');
      });
    });

    test('HTTP: the translators and the re-hearing give a Refusal', () {
      fakeAsync((async) {
        final compatible = FakeHttp((r) => answer(400, [fixture('compatible_refused.json')]));
        Object? rehearError;
        unawaited(QwenAsrFlash(endpoint, compatible).rehear(Uint8List(3200), pinned: Lang.en).catchError((Object e) {
          rehearError = e;
          return '';
        }));
        final errors = [
          errorOf(async, QwenMt(endpoint, compatible).translate(request('Hello.'))),
          errorOf(async, QwenMt(endpoint, compatible, price: QwenMt.flash).translate(request('Hello.'))),
          errorOf(async, QwenChat(endpoint, compatible).translate(request('Hello.'))),
          rehearError,
        ];
        for (final e in errors) {
          expect(e, isA<Refusal>());
          expect('$e', 'HTTP 400: Arrearage: $deniedMore');
        }
        async.elapse(const Duration(seconds: 15));
      });
    });

    // The codes Alibaba's error-code page gives for a refused account or key (read 7 Dec 2026), written out here and
    // not taken from the code, with the two of a spending cap and of a used-up free quota (fix round 2).
    const codes = [
      'Arrearage', 'InvalidApiKey', 'invalid_api_key', 'NOT AUTHORIZED', 'AccessDenied', 'access_denied',
      'AccessDenied.Unpurchased', 'Model.AccessDenied', 'Workspace.AccessDenied', 'PrepaidBillOverdue',
      'PostpaidBillOverdue', 'CommodityNotPurchased', 'BudgetLimitExceeded', 'AllocationQuota.FreeTierOnly',
    ];

    test('each code on the list is a Refusal, by the list, over a WebSocket and over HTTP; Throttling is not', () {
      fakeAsync((async) {
        final created = fixtureLines('qwen_asr_realtime_refused.jsonl').first; // session.created
        for (final code in [...codes, 'Throttling']) {
          final refused = code != 'Throttling';
          expect(endpoint.refusal(code, 'no (fake)')?.text, refused ? '$code: no (fake)' : isNull, reason: code);

          final sockets = FakeSockets()
            ..onOpen = (s) => s
              ..serve(created)
              ..serve({'code': code, 'message': 'no (fake)', 'request_id': 'r-1'});
          Object? socketError;
          unawaited(QwenAsrRealtime(endpoint, rehearer: _NoRehear(), open: sockets.open)
              .connect(firstSample: 0)
              .then<void>((_) {}, onError: (Object e) => socketError = e));
          async.flushMicrotasks();
          expect(socketError, refused ? isA<Refusal>() : isA<ProviderError>(), reason: code);
          expect('$socketError', refused ? '$code: no (fake)' : 'error $code: no (fake)', reason: code);

          final body = jsonEncode({'error': {'code': code, 'message': 'no (fake)'}});
          final http = FakeHttp((r) => answer(400, [body]));
          final httpError = errorOf(async, QwenMt(endpoint, http).translate(request('Hi.')));
          expect(httpError, refused ? isA<Refusal>() : isA<ProviderError>(), reason: code);
          expect('$httpError', 'HTTP 400: $code: no (fake)', reason: code);
        }
        async.elapse(const Duration(seconds: 15));
      });
    });

    test('a listed code inside an HTTP 200 answer is a Refusal too: the translator stream', () {
      fakeAsync((async) {
        final chat = FakeHttp((r) => answer(200, ['data: ${fixture('compatible_refused.json').trim()}\n\n']));
        final e = errorOf(async, QwenMt(endpoint, chat).translate(request('Hello.')));
        expect(e, isA<Refusal>());
        expect('$e', 'Arrearage: $deniedMore');
        async.elapse(const Duration(seconds: 15));
      });
    });
  });

  group('In the call', () {
    const refusal = Refusal('Arrearage: $denied');
    final script = [
      Utterance('Good morning.', at: 1.0, seconds: 1.0),
      Utterance('请坐，喝杯茶。', at: 4.0, seconds: 1.2),
    ];

    test('a recognizer refused at the connect is not tried again: the call ends with the refusal', () {
      fakeAsync((async) {
        final h = Harness(async, script);
        h.recognizer
          ..failConnects = 1000
          ..connectError = refusal;
        h.start();
        h.run(60);
        expect(h.recognizer.connectCalls, 1);
        expect(h.session.status, SessionStatus.stopped);
        expect(h.session.refusal, refusal);
        expect(h.memory.traces('connection').single, containsPair('state', 'refused'));
        expect(h.memory.rows.last, containsPair('refusal', 'Arrearage: $denied'));
        h.drain();
      });
    });

    test('a recognizer refused right after it opened is not tried again either, and it is no reconnect', () {
      fakeAsync((async) {
        final h = Harness(async, script);
        h.recognizer
          ..closeAtOnce = 1
          ..closeRefusal = refusal;
        h.start();
        h.run(60);
        expect(h.recognizer.connectCalls, 1);
        expect(h.session.status, SessionStatus.stopped);
        expect(h.session.refusal, refusal);
        expect(h.memory.rows.last, containsPair('refusal', 'Arrearage: $denied'));
        expect(h.memory.traces('connection').map((t) => t['state']), ['open', 'refused']);
        expect([h.session.reconnects, h.memory.rows.last['reconnects'], h.memory.record.reconnects], [0, 0, 0],
            reason: 'the session, session_end and the export (which counts the closed connections) count none');
        h.drain();
      });
    });

    test('any other failure to connect is tried again as before, and the call goes on', () {
      fakeAsync((async) {
        final h = Harness(async, script);
        h.recognizer.failConnects = 5;
        h.start();
        h.run(12);
        expect(h.recognizer.connectCalls, 6);
        expect(h.session.status, SessionStatus.running);
        expect(h.session.refusal, isNull);
        h.stop();
        expect(h.memory.rows.last.containsKey('refusal'), isFalse);
        h.drain();
      });
    });

    test('a translator refused: each sentence fails as before, the call goes on, and the refusal is kept once', () {
      fakeAsync((async) {
        final h = Harness(async, script);
        h.translator
          ..failNext = 1000
          ..failure = refusal;
        h.start();
        h.run(10);
        expect(h.session.status, SessionStatus.running);
        expect(h.session.refusal, refusal);
        expect(h.sentences.map((s) => (s.heard, s.state)),
            [('Good morning.', SentenceState.notTranslated), ('请坐，喝杯茶。', SentenceState.notTranslated)]);
        h.stop();
        h.drain();
      });
    });

    test('a voice refused: the text stays, the call goes on, and the refusal is kept', () {
      fakeAsync((async) {
        final h = Harness(async, script);
        h.voice
          ..failing.addAll([for (final u in script) FakeTranslator.marked(u.text, u.label == 'zh' ? Lang.en : Lang.zh)])
          ..failure = refusal;
        h.start();
        h.run(10);
        expect(h.session.status, SessionStatus.running);
        expect(h.session.refusal, refusal);
        expect(h.sentences.map((s) => (s.state, s.reason)),
            [(SentenceState.textOnly, 'voice_error'), (SentenceState.textOnly, 'voice_error')]);
        h.stop();
        h.drain();
      });
    });

    // A refused first try is the run's error at once, so a retry that would have failed another way cannot hide it;
    // and a refused second try, while the first that ran out of time is still awaited, ends the run with it too.
    for (final (name, fails, calls) in [
      ('a refused first try is not tried again', [(soon, refusal as Object), (soon, unavailable)], 1),
      ('a refused second try ends the run at once', [(slow, unavailable as Object), (soon, refusal)], 2),
    ]) {
      test('$name: the refusal is the error of the translation and reaches the call', () {
        fakeAsync((async) {
          final translator = _Failing(fails);
          final h = Harness(async, script.take(1).toList(), translator: translator);
          h.start();
          h.run(10);
          expect(translator.calls, calls);
          expect(h.session.refusal, refusal);
          expect(h.memory.traces('translate_request').map((t) => (t['attempts'], t['outcome'], t['error'])),
              [(calls, 'error', 'Arrearage: $denied')]);
          expect(h.sentences.map((s) => (s.state, s.reason)), [(SentenceState.notTranslated, 'translator_error')]);
          h.stop();
          h.drain();
        });
      });

      test('$name: the same in the retrying stage (the re-hearing)', () {
        fakeAsync((async) {
          var n = 0;
          StageResult<String>? result;
          unawaited(RetryingStage<String>(() async {
            final (wait, error) = fails[n++];
            await Future<void>.delayed(wait);
            throw error;
          }, const Duration(milliseconds: 2500)).result.then((r) => result = r));
          async.elapse(const Duration(seconds: 10));
          expect(n, calls);
          expect((result!.attempts, result!.outcome, result!.error), (calls, 'error', refusal));
        });
      });
    }

    test('a refused voice is not tried again: one request, and the refusal reaches the call', () {
      fakeAsync((async) {
        final voice = _Failing([(soon, refusal), (soon, unavailable)]);
        final h = Harness(async, script.take(1).toList(), voice: voice);
        h.start();
        h.run(10);
        expect(voice.calls, 1);
        expect(h.session.refusal, refusal);
        expect(h.memory.traces('voice_request').map((t) => (t['attempt'], t['outcome'], t['error'])),
            [(1, 'error', 'Arrearage: $denied')]);
        expect(h.sentences.map((s) => (s.state, s.reason)), [(SentenceState.textOnly, 'voice_error')]);
        h.stop();
        h.drain();
      });
    });

    test('a voice refused in a later clause, after audio came: the refusal reaches the call, the audio stays', () {
      fakeAsync((async) {
        final h = Harness(async, script.take(1).toList(), speedups: const Speedups(earlyTranslation: false));
        h.translator.pieces['Good morning.'] = ['早上好我的朋友，', '请坐下来喝杯茶。'];
        h.voice
          ..failing.add('请坐下来喝杯茶。')
          ..failure = refusal;
        h.start();
        h.run(10);
        expect(h.voicesIn(Lang.zh), ['早上好我的朋友，', '请坐下来喝杯茶。']);
        expect(h.session.refusal, refusal);
        final r = h.record('Good morning.');
        expect((r['state'], r['voice_broken']), ('played', true));
        expect(r['voice_ms'] as int, greaterThan(0));
        h.stop();
        h.drain();
      });
    });

    test('the refusal that ends the call replaces an earlier one that did not', () {
      fakeAsync((async) {
        const model = Refusal('AccessDenied: no access to the model (fake)');
        final h = Harness(async, script);
        h.translator
          ..failNext = 1000
          ..failure = model;
        h.start();
        h.run(3.5);
        expect([h.session.status, h.session.refusal], [SessionStatus.running, model]);
        h.recognizer.current.refuse(refusal);
        h.run(5);
        expect(h.session.status, SessionStatus.stopped);
        expect(h.session.refusal, refusal);
        expect(h.memory.rows.last, containsPair('refusal', 'Arrearage: $denied'));
        h.drain();
      });
    });

    test('a realtime voice refused at Start is shown at once, before any sentence is voiced', () {
      fakeAsync((async) {
        final lines = fixtureLines('qwen_tts_realtime_refused.jsonl');
        final sockets = FakeSockets()..onOpen = (s) => lines.forEach(s.serve);
        final h = Harness(async, script, voice: QwenTtsRealtime(endpoint, open: sockets.open));
        h.start();
        h.run(0.5);
        expect(h.sentences, isEmpty);
        expect(h.session.refusal?.text, 'Arrearage: $denied');
        expect(h.session.status, SessionStatus.running, reason: "the voice's refusal does not end the call");
        expect(h.memory.traces('warm_up').single['error'], 'Arrearage: $denied');
        h.stop();
        h.drain();
      });
    });

    // Rule 5: once Stop has begun, a later refusal changes nothing on the screen; the screen shows what the journal
    // holds.
    test('once Stop has begun a later refusal changes nothing: a voice line refused at Start, the other still pending',
        () {
      fakeAsync((async) {
        final lines = fixtureLines('qwen_tts_realtime_refused.jsonl');
        final sockets = FakeSockets();
        sockets.onOpen = (s) {
          if (sockets.opened.length == 1) lines.forEach(s.serve); // the other line gets no answer
        };
        final h = Harness(async, script, voice: QwenTtsRealtime(endpoint, open: sockets.open));
        h.start();
        h.run(0.5);
        expect(sockets.opened, hasLength(2));
        expect(h.session.refusal, isNull, reason: 'the warm-up waits for both lines (Codex item 3, written down)');
        h.stop();
        expect(h.memory.rows.last['type'], 'session_end');
        expect(h.memory.rows.last.containsKey('refusal'), isFalse);
        h.drain();
        expect(h.session.refusal, isNull, reason: "the pending line's close released the refusal after session_end");
      });
    });

    test('once Stop has begun a later refusal changes nothing: the recognizer refused while the microphone stops', () {
      fakeAsync((async) {
        const model = Refusal('AccessDenied: no access to the model (fake)');
        final h = Harness(async, script);
        h.translator
          ..failNext = 1000
          ..failure = model;
        h.mic.stopDelay = const Duration(seconds: 1);
        h.start();
        h.run(3.5);
        expect(h.session.refusal, model);
        var stopped = false;
        unawaited(h.session.stop().then((_) => stopped = true));
        h.run(0.3);
        expect(h.session.status, SessionStatus.stopping);
        h.recognizer.current.refuse(refusal);
        h.run(5);
        expect(stopped, isTrue);
        expect(h.session.refusal, model, reason: 'Stop was pressed first: its reason stays');
        expect(h.memory.rows.last, containsPair('refusal', model.text));
        h.drain();
      });
    });

    test('a refused early translation reaches the call, though the final request fails another way (HTTP 503 twice)',
        () {
      fakeAsync((async) {
        final translator = _Failing([(soon, refusal), for (var i = 0; i < 8; i++) (soon, unavailable)]);
        final h = Harness(async, script.take(1).toList(),
            translator: translator, speedups: const Speedups(), eosMs: 1500); // the early answer comes before the final
        h.start();
        h.run(10);
        expect(h.memory.traces('early_translation').map((t) => t['reason']), ['early_failed']);
        expect(h.memory.traces('translate_request').map((t) => (t['attempts'], t['error'])), [(2, '$unavailable')]);
        expect(translator.calls, 3);
        expect(h.session.refusal, refusal);
        h.stop();
        h.drain();
      });
    });
  });

  group('On the screen', () {
    const line = 'Refused by the service: Arrearage: $denied';

    Future<(AppController, FakeRecognizer, FakeTranslator, List<int>, FakeMic, FakeAudio)> app(
        WidgetTester tester) async {
      tester.view.physicalSize = const Size(1100, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final dir = Directory.systemTemp.createTempSync('lt2_refusal_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final clock = TesterClock(tester);
      final (audio, mic) = (FakeAudio(clock), FakeMic());
      final recognizer = FakeRecognizer([Utterance('Good morning.', at: 1.0, seconds: 1.0)]);
      final translator = FakeTranslator();
      final closes = <int>[0];
      final controller = AppController(
        paths: AppPaths.inFolder(dir, Directory(joinPath(dir.path, 'sessions'))),
        clock: clock,
        backend: audio,
        ops: FileOps(pause: (_) {}),
        windows: true,
        stages: (keys, settings) => (
          recognizer: recognizer,
          translator: translator,
          voice: FakeVoice(),
          prices: const StagePrices(),
          setup: const {'endpoint_host': 'fake'},
          close: () => closes[0]++,
        ),
        mic: (before) => mic,
      );
      expect(controller.saveKey('sk-fake-key-for-tests'), isNull);
      await tester.pumpWidget(LiveTranslatorApp(controller: controller));
      return (controller, recognizer, translator, closes, mic, audio);
    }

    testWidgets('a refused recognizer: the call ends, its stages close, and one line says why', (tester) async {
      final (controller, recognizer, _, closes, _, _) = await app(tester);
      recognizer
        ..failConnects = 1000
        ..connectError = const Refusal('Arrearage: $denied');
      await tester.tap(find.byKey(const ValueKey('start-stop')));
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 30));
      expect(controller.session!.status, SessionStatus.stopped);
      expect(closes.single, 1, reason: "the controller's Stop ended the call: its stages closed");
      expect(recognizer.connectCalls, 1);
      expect(find.text(line), findsOneWidget);
      expect(find.text(noRecognizer), findsNothing);
      expect(find.text('Start Live Translation'), findsOneWidget);
      await tester.pump(const Duration(seconds: 15));
    });

    testWidgets('a refused translator: one line, once, while the call goes on', (tester) async {
      final (controller, _, translator, _, _, _) = await app(tester);
      translator
        ..failNext = 1000
        ..failure = const Refusal('Arrearage: $denied');
      await tester.tap(find.byKey(const ValueKey('start-stop')));
      await tester.pump(const Duration(seconds: 6));
      expect(controller.session!.status, SessionStatus.running);
      expect(find.text(line), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('start-stop')));
      await tester.pump(const Duration(seconds: 3));
      expect(controller.session!.status, SessionStatus.stopped);
      expect(find.text(line), findsOneWidget, reason: 'the line stays after Stop');
      await tester.pump(const Duration(seconds: 15));
    });

    testWidgets('a call ended by a refusal while the microphone is silent and the output lost: only the refusal, '
        'no device warning, no Resume', (tester) async {
      final (controller, recognizer, _, _, mic, audio) = await app(tester);
      final resume = find.widgetWithText(TextButton, 'Resume');
      await tester.tap(find.byKey(const ValueKey('start-stop')));
      await tester.pump(const Duration(seconds: 3));
      mic.away = true;
      audio
        ..stop()
        ..openResult = -3;
      await tester.pump(const Duration(seconds: 5));
      expect(find.text('$noMicrophone $noOutput'), findsOneWidget, reason: 'both are lacking in the running call');
      expect(resume, findsOneWidget);
      recognizer.current.refuse(const Refusal('Arrearage: $denied'));
      await tester.pump(const Duration(seconds: 3));
      expect(controller.session!.status, SessionStatus.stopped);
      expect([controller.session!.devices.micSilent, controller.session!.devices.outputLost], [true, true]);
      expect(find.text(line), findsOneWidget, reason: 'the stopped call has no microphone or output to warn of');
      expect(resume, findsNothing);
      await tester.pump(const Duration(seconds: 15));
    });
  });
}
