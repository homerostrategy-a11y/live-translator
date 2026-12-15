import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/translation.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import 'package:live_translator_2/providers/alibaba/qwen_asr_flash.dart';
import '../tool/chain/qwen_chat.dart';
import '../tool/chain/qwen_mt.dart';
import 'package:live_translator_2/providers/transport.dart';

import '../tool/probe.dart' show optionError;
import '../tool/probe_stages.dart' show probeTranslator;
import 'fakes/fake_wire.dart';
import 'fakes/harness.dart';
import 'fakes/json_map.dart';

const String key = 'k3y-fake-0123456789abcdef';
const AlibabaEndpoint endpoint = AlibabaEndpoint(key);
const Map<String, String> glossary = {'Bolton': '博尔顿', 'Boston': '波士顿', 'trade fair': '展会'};

TranslationRequest request(String text, Lang from, {List<ContextTurn> context = const []}) =>
    TranslationRequest(text: text, from: from, context: context, glossary: glossary);

/// Every update of a translation, or the error that ended it.
Future<(List<TranslationUpdate>, Object?)> collect(Stream<TranslationUpdate> s) async {
  final out = <TranslationUpdate>[];
  try {
    await for (final u in s) {
      out.add(u);
    }
    return (out, null);
  } catch (e) {
    return (out, e);
  }
}

void main() {
  group('qwen-mt', () {
    test('one user message, translation options with the sentence\'s terms, streamed, with tokens', () async {
      final http = FakeHttp((r) => answer(200, sseEvents('qwen_mt_lite.sse'))); // a real answer (P1b-2, run t1)
      final mt = QwenMt(endpoint, http);
      final (updates, error) =
          await collect(mt.translate(request('Are we meeting at the station in Bolton tomorrow?', Lang.en)));
      expect(error, isNull);
      final r = http.requests.single;
      expect(r.url.toString(), 'https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions');
      expect(r.headers['Authorization'], 'Bearer $key');
      expect(r.headers['Content-Type'], startsWith('application/json'));
      expect(r.headers.containsKey('X-DashScope-SSE'), isFalse);
      expect(r.json, {
        'model': 'qwen-mt-lite',
        'messages': [
          {'role': 'user', 'content': 'Are we meeting at the station in Bolton tomorrow?'},
        ],
        'stream': true,
        'stream_options': {'include_usage': true},
        'translation_options': {
          'source_lang': 'English',
          'target_lang': 'Chinese',
          'terms': [
            {'source': 'Bolton', 'target': '博尔顿'},
          ],
        },
      });
      // Each chunk holds only its new text (P1b-2, item 14); the tokens come in a chunk of their own after the text.
      // The stop chunk gives an update of its own (the answer is whole there: the coordinator's decision (a), P1b-2/3
      // fix round 1), and the tokens' own chunk the last (P1b-2/3 fix round 2); `[DONE]` adds no update.
      const whole = '我们明天下午在火车站见面吗？';
      expect(updates.map((u) => u.text), ['我们', '我们明天', '我们明天下午', '我们明天下午在', whole, whole, whole]);
      expect(updates.map((u) => u.usage == null), [true, true, true, true, true, true, false]);
      expect(updates.last.usage!.inputTokens, 77);
      expect(updates.last.usage!.outputTokens, 8);
      expect(http.closes, 0, reason: 'the client stays open for the next sentence');
    });

    test('Chinese to English turns the terms round; flash is the same adapter', () async {
      final http = FakeHttp((r) => answer(200, sseEvents('qwen_mt_lite.sse')));
      final (updates, error) =
          await collect(QwenMt(endpoint, http, price: QwenMt.flash).translate(request('在博尔顿见我。', Lang.zh)));
      // Item 9 of the P1b-2/3 fix round: what the flash model's answer gives back, not only what was asked.
      expect(error, isNull);
      expect(updates.last.text, '我们明天下午在火车站见面吗？');
      expect((updates.last.usage?.inputTokens, updates.last.usage?.outputTokens), (77, 8));
      final body = http.requests.single.json;
      expect(body['model'], 'qwen-mt-flash');
      expect(body['translation_options'], {
        'source_lang': 'Chinese',
        'target_lang': 'English',
        'terms': [
          {'source': '博尔顿', 'target': 'Bolton'},
        ],
      });
      await collect(QwenMt(endpoint, http).translate(request('Which city?', Lang.en)));
      expect((http.requests.last.json['translation_options'] as JsonMap).containsKey('terms'), isFalse);
    });

    test('errors: an HTTP refusal, an error in the stream, an answer cut short; never the key', () async {
      final refused = FakeHttp((r) => answer(401, [fixture('compatible_error.json')]));
      final (_, e1) = await collect(QwenMt(endpoint, refused).translate(request('Hello', Lang.en)));
      expect(e1, isA<Refusal>(), reason: 'a refused key is final (P1b-1 fix round)');
      expect('$e1', allOf(startsWith('HTTP 401: invalid_api_key: Incorrect API key'), isNot(contains(key))));
      final other = fixture('compatible_error.json').replaceAll('invalid_api_key', 'invalid_parameter_error');
      final (_, e0) =
          await collect(QwenMt(endpoint, FakeHttp((r) => answer(400, [other]))).translate(request('Hi', Lang.en)));
      expect(e0, isA<ProviderError>());
      expect((e0 as ProviderError).status, 400);
      expect(e0.code, 'invalid_parameter_error');
      expect('$e0', isNot(contains(key)));

      final inStream = FakeHttp((r) => answer(200, [
            sseEvents('qwen_mt_clauses.sse')[1],
 'data: {"error":{"code":"data_inspection_failed","message":"Input data may contain inappropriate content. $key"}}\n\n',
          ]));
      final (u2, e2) = await collect(QwenMt(endpoint, inStream).translate(request('Hello', Lang.en)));
      expect(u2.map((u) => u.text), ['我们明天下午，']);
      expect('$e2', allOf(contains('data_inspection_failed'), isNot(contains(key))));

      final cut = FakeHttp((r) => answer(200, sseEvents('qwen_mt_clauses.sse').take(3).toList()));
      final (u3, e3) = await collect(QwenMt(endpoint, cut).translate(request('Hello', Lang.en)));
      expect(u3, hasLength(2));
      expect('$e3', contains('stopped before its end'));
    });

    test('an error answer whose body stalls is read for 5 s, and then its reading ends and its connection closes', () {
      fakeAsync((async) {
        final bodies = <StreamController<List<int>>>[];
        final http = FakeHttp((r) {
          final body = StreamController<List<int>>(onCancel: () => Future<void>.value()); // a future of this zone
          bodies.add(body);
          return WireResponse(400, body.stream);
        });
        final mt = QwenMt(endpoint, http);
        final errors = <Object>[];
        mt.translate(request('One', Lang.en)).listen(null, onError: errors.add); // no byte at all
        mt.translate(request('Two', Lang.en)).listen(null, onError: errors.add);
        async.elapse(const Duration(seconds: 3));
        bodies[1].add(utf8.encode('{"error":')); // a piece 3 s in, then nothing
        async.elapse(const Duration(milliseconds: 1900));
        expect(errors, isEmpty);
        async.elapse(const Duration(milliseconds: 200));
        expect(errors.map((e) => (e as ProviderError).status), [400, 400]);
        expect(bodies.map((b) => b.hasListener), [false, false], reason: 'the reading ends with the wait');
        expect(http.abandoned, 2);
        expect(async.pendingTimers, isEmpty);
      });
    });

    // Last corrections, Q-A.
    test('an error answer that stalls inside a character and never takes the cancel gives its status at 5 s', () {
      fakeAsync((async) {
        final body = StreamController<List<int>>(onCancel: () => Completer<void>().future); // never acknowledged
        final mt = QwenMt(endpoint, FakeHttp((r) => WireResponse(429, body.stream)));
        final errors = <Object>[];
        mt.translate(request('One', Lang.en)).listen(null, onError: errors.add);
        body.add(const [0xE4, 0xB8]); // the first two bytes of 中, then nothing
        async.elapse(const Duration(milliseconds: 4900));
        expect(errors, isEmpty);
        async.elapse(const Duration(milliseconds: 200));
        expect(errors.map((e) => (e as ProviderError).status), [429]);
        expect(body.hasListener, isFalse);
      });
    });

    test('an error answer whose body fails, or is not UTF-8, gives its status and what could be read', () {
      fakeAsync((async) {
        final failing = StreamController<List<int>>();
        final bodies = [failing.stream, Stream<List<int>>.value(const [0x7B, 0xFF, 0x7D])];
        final mt = QwenMt(endpoint, FakeHttp((r) => WireResponse(500, bodies.removeAt(0))));
        final errors = <Object>[];
        mt.translate(request('One', Lang.en)).listen(null, onError: errors.add);
        mt.translate(request('Two', Lang.en)).listen(null, onError: errors.add);
        async.flushMicrotasks();
        failing
          ..add(utf8.encode('{"error":{"message":"busy"'))
          ..addError(const SocketException('reset')); // the body fails while it is read
        async.flushMicrotasks();
        expect(errors.map((e) => '${e.runtimeType} $e'),
            ['ProviderError HTTP 500: {\u{FFFD}}', 'ProviderError HTTP 500: {"error":{"message":"busy"']);
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('an answer the service cut short at its length limit is no translation, though [DONE] follows', () async {
      final http = FakeHttp((r) => answer(200, [
            'data: {"choices":[{"delta":{"content":"Only send"},"finish_reason":"length"}]}\n\n',
            'data: [DONE]\n\n',
          ]));
      final (updates, error) = await collect(QwenMt(endpoint, http).translate(request('只发这一批货。', Lang.zh)));
      expect(updates.map((u) => u.text), ['Only send']);
      expect(error, isA<ProviderError>());
      expect('$error', contains('cut short'));
    });

    test('through a translation run, the first clause reaches the voice before the answer ends', () {
      fakeAsync((async) {
        final http = FakeHttp((r) => answer(200, sseEvents('qwen_mt_clauses.sse'),
            first: const Duration(milliseconds: 300), gap: const Duration(milliseconds: 200)));
        final mt = QwenMt(endpoint, http);
        final run =
            TranslationRun(() => mt.translate(request('Are we meeting at the station tomorrow afternoon?', Lang.en)),
            const Duration(milliseconds: 2500), FakeClock(async));
        final clauses = <(int, String)>[];
        run.feed.read().listen((c) => clauses.add((async.elapsed.inMilliseconds, c)));
        StageResult<String>? result;
        unawaited(run.result.then((r) => result = r));
        async.elapse(const Duration(seconds: 3));
        expect(clauses, [(500, '我们明天下午，'), (700, '在车站见面吗？')]);
        expect(result!.value, '我们明天下午，在车站见面吗？');
        expect(result!.outcome, 'ok');
      });
    });

    // The coordinator's decision (a) of the P1b-2/3 fix round: the stop chunk makes the answer whole. A real answer
    // (P1b-2, run t3, `qwen3.8-flash`): four pieces of text, the stop, the tokens, `[DONE]`. Its one English clause
    // ends with no space after its stop, so before the stop no clause is complete and no try is kept.
    for (final cut in [true, false]) {
      test('at the stop chunk the voice gets the last clause and the card the whole text, before [DONE]'
          '${cut ? '' : ' (the voice gets the translation whole)'}', () {
        fakeAsync((async) {
          final body = StreamController<List<int>>();
          final events = sseEvents('qwen_chat_flash.sse');
          final meter = <(int, int, int)>[];
          final cards = <String>[];
          final run = TranslationRun(
              () => QwenChat(endpoint, FakeHttp((r) => WireResponse(200, body.stream)))
                  .translate(request('我们明天下午在火车站见面。', Lang.zh)),
              const Duration(milliseconds: 2500), FakeClock(async),
              cutClauses: cut, onMeter: (n, u) => meter.add((n, u.inputTokens, u.outputTokens)))
            ..onClauses = cards.add;
          final voice = <String>[];
          var fed = false;
          run.feed.read().listen(voice.add, onDone: () => fed = true);
          StageResult<String>? result;
          unawaited(run.result.then((r) => result = r));
          const whole = 'We will meet at the railway station tomorrow afternoon.';
          for (final e in events.take(6)) {
            body.add(utf8.encode(e)); // up to the stop chunk
          }
          async.elapse(const Duration(milliseconds: 100));
          expect([voice, fed, cards.lastOrNull, result], [
            [whole],
            true,
            whole,
            null,
          ], reason: 'the result waits for the stream\'s end');
          for (final e in events.skip(6)) {
            body.add(utf8.encode(e)); // the tokens and [DONE]
          }
          async.elapse(const Duration(milliseconds: 100));
          expect((result?.outcome, result?.value, result?.attempts), ('ok', whole, 1));
          expect(meter, [(1, 0, 0), (0, 141, 10)], reason: 'the tokens after the stop are the sentence\'s');
          unawaited(body.close());
          async.elapse(const Duration(seconds: 6));
          expect(async.pendingTimers, isEmpty);
        });
      });
    }

    for (final after in ['an error', 'the time limit']) {
      test('after the stop chunk, $after ends the run ok with the whole text', () {
        fakeAsync((async) {
          final body = StreamController<List<int>>(), never = StreamController<List<int>>();
          final http = FakeHttp((r) => WireResponse(200, body.stream));
          final requests = <TranslationRequest>[];
          final run = TranslationRun(() {
            requests.add(request('我们明天下午在火车站见面。', Lang.zh));
            final chat =
                QwenChat(endpoint, requests.length == 1 ? http : FakeHttp((r) => WireResponse(200, never.stream)));
            return chat.translate(requests.last);
          }, const Duration(milliseconds: 2500), FakeClock(async));
          final voice = <String>[];
          run.feed.read().listen(voice.add);
          StageResult<String>? result;
          unawaited(run.result.then((r) => result = r));
          for (final e in sseEvents('qwen_chat_flash.sse').take(6)) {
            body.add(utf8.encode(e));
          }
          async.elapse(const Duration(milliseconds: 100));
          if (after == 'an error') {
            body.addError(const SocketException('reset')); // the body fails before the tokens and [DONE]
            async.elapse(const Duration(milliseconds: 100));
          } else {
            async.elapse(const Duration(milliseconds: 4800)); // nothing more: the kept try's 5 s pass
            expect(result, isNull);
            async.elapse(const Duration(milliseconds: 200));
          }
          const whole = 'We will meet at the railway station tomorrow afternoon.';
          expect((result?.outcome, result?.value, result?.error), ('ok', whole, null));
          expect([voice, requests.length], [[whole], 1], reason: 'no second request');
          unawaited(body.close());
          unawaited(never.close());
          async.elapse(const Duration(seconds: 6));
        });
      });
    }

    // Codex (a) of the diff check of fix round 1: the tokens reach the run when their chunk comes, not at [DONE], so
    // a body that fails after them, or stops until the time limit, still leaves them on the sentence; counted once.
    for (final after in ['an error', 'the time limit', '[DONE]']) {
      test('the tokens after the stop chunk reach the run at their own chunk; then $after: counted once', () {
        fakeAsync((async) {
          final body = StreamController<List<int>>();
          final meter = <(int, int, int)>[];
          final run = TranslationRun(
              () => QwenChat(endpoint, FakeHttp((r) => WireResponse(200, body.stream)))
                  .translate(request('我们明天下午在火车站见面。', Lang.zh)),
              const Duration(milliseconds: 2500), FakeClock(async),
              onMeter: (n, u) => meter.add((n, u.inputTokens, u.outputTokens)));
          StageResult<String>? result;
          unawaited(run.result.then((r) => result = r));
          final events = sseEvents('qwen_chat_flash.sse');
          for (final e in events.take(7)) {
            body.add(utf8.encode(e)); // up to the tokens' chunk, not [DONE]
          }
          async.elapse(const Duration(milliseconds: 100));
          expect(meter, [(1, 0, 0), (0, 141, 10)], reason: 'the tokens before [DONE]');
          if (after == 'an error') body.addError(const SocketException('reset'));
          if (after == '[DONE]') body.add(utf8.encode(events[7]));
          async.elapse(Duration(milliseconds: after == 'the time limit' ? 4900 : 100)); // the kept try's 5 s
          expect((result?.outcome, result?.value), ('ok', 'We will meet at the railway station tomorrow afternoon.'));
          expect(meter, [(1, 0, 0), (0, 141, 10)], reason: 'once');
          unawaited(body.close());
          async.elapse(const Duration(seconds: 6));
        });
      });
    }
  });

  group('fast chat model', () {
    test('the prompt holds the rules, the terms and the last 6 turns; thinking off; streamed with tokens', () async {
      final http = FakeHttp((r) => answer(200, sseEvents('qwen_chat_flash.sse')));
      final context = [for (var i = 1; i <= 8; i++) ContextTurn(i.isEven ? Lang.zh : Lang.en, 'heard $i', 'said $i')];
      final (updates, error) =
          await collect(QwenChat(endpoint, http).translate(request('我们明天下午在博尔顿见面。', Lang.zh, context: context)));
      expect(error, isNull);
      final body = http.requests.single.json;
      expect(body['model'], 'qwen3.8-flash');
      expect(body['enable_thinking'], false);
      expect(body['stream'], true);
      expect(body['stream_options'], {'include_usage': true});
      final messages = body['messages'] as List<Object?>;
      expect(messages, hasLength(2));
      expect(messages.last, {'role': 'user', 'content': '我们明天下午在博尔顿见面。'});
      final prompt = (messages.first as JsonMap)['content'] as String;
      expect(prompt, contains('from Mandarin Chinese into English'));
      expect(prompt, contains('figure as digits'));
      expect(prompt, contains('"博尔顿" -> "Bolton"'));
      expect(prompt, isNot(contains('Boston')));
      expect(prompt, isNot(contains('heard 2 ')));
      expect(prompt, contains('English speaker: heard 3 => said 3'));
      expect(prompt, contains('Mandarin speaker: heard 8 => said 8'));
      // A real answer (P1b-2, run t3): its own chunk for the stop, and the tokens with their details in the next.
      const whole = 'We will meet at the railway station tomorrow afternoon.';
      expect(updates.map((u) => u.text), ['We', 'We will', 'We will meet at the railway', whole, whole, whole]);
      expect((updates.last.usage!.inputTokens, updates.last.usage!.outputTokens), (141, 10));
    });

    test('English to Chinese asks for Simplified Chinese', () {
      final p = QwenChat.prompt(request('Meet me in Boston.', Lang.en));
      expect(p, contains('from English into Simplified Chinese (Mandarin)'));
      expect(p, contains('"Boston" -> "波士顿"'));
      expect(p, isNot(contains('context only')));
    });
  });

  group('the connection of the translators (speedup 4)', () {
    test('warm-up is one request to the host, with no key and no model call; the translation goes over it', () {
      fakeAsync((async) {
        const workspace = AlibabaEndpoint(key, workspaceId: 'ws-1', workspaceHost: true);
        for (final ep in [endpoint, workspace]) {
          for (final make in <Translator Function(AlibabaEndpoint, WireHttp)>[QwenMt.new, QwenChat.new]) {
            final http = FakeHttp((r) => answer(200, sseEvents('qwen_mt_clauses.sse')));
            final stage = make(ep, http);
            final warm = stage as WarmStage;
            unawaited(warm.warmUp());
            async.flushMicrotasks();
            expect(http.warms, [(Uri.parse('https://${ep.hostName}/'), 1)]);
            expect(http.requests, isEmpty, reason: 'no model call');
            expect('${http.warms}', isNot(contains(key)));
            stage.translate(request('Hello', Lang.en)).listen(null);
            async.flushMicrotasks();
            expect(http.requests.single.url.host, ep.hostName);
            expect((http.requests.single.connection, http.opened), (1, 1), reason: 'over the warm connection');
            unawaited(warm.close());
            async.flushMicrotasks();
            expect(http.closes, 0, reason: 'the client belongs to the call: its owner closes it after the call');
          }
        }
      });
    });

    test("a warm-up that fails goes to the session's handler and nowhere else", () {
      fakeAsync((async) {
        final http = FakeHttp((r) => answer(200, sseEvents('qwen_mt_clauses.sse')))
          ..warmError = const SocketException('Failed host lookup (fake)');
        final errors = <Object>[];
        warmUp([QwenMt(endpoint, http)], errors.add);
        async.flushMicrotasks();
        expect(errors, [isA<SocketException>()], reason: 'and no uncaught error: the stage opens on first use');
      });
    });

    test('an answer read to its end leaves its connection to the next sentence; so does an abandoned one', () {
      fakeAsync((async) {
        final http =
            FakeHttp((r) => answer(200, sseEvents('qwen_mt_clauses.sse'), gap: const Duration(milliseconds: 50)));
        final mt = QwenMt(endpoint, http);
        for (final text in ['One', 'Two']) {
          var done = false;
          mt.translate(request(text, Lang.en)).listen(null, onDone: () => done = true);
          async.elapse(const Duration(seconds: 1));
          expect(done, isTrue);
        }
        expect(http.requests.map((r) => r.connection), [1, 1]);
        // A try cancelled while its answer streams (an early translation dropped, the losing try of
        // a run): the rest of the answer is read out behind it, and its connection is there again.
        final seen = <String>[];
        final abandoned = mt.translate(request('Three', Lang.en)).listen((u) => seen.add(u.text));
        async.elapse(const Duration(milliseconds: 60));
        unawaited(abandoned.cancel());
        async.elapse(const Duration(milliseconds: 200)); // the last piece of the answer comes 250 ms in
        expect(seen, ['我们明天下午，'], reason: 'nothing more reaches the one who left');
        expect(async.pendingTimers, isEmpty, reason: 'read out: nothing waits for the 3 s');
        mt.translate(request('Four', Lang.en)).listen(null);
        async.elapse(const Duration(seconds: 1));
        expect(http.requests.map((r) => r.connection), [1, 1, 1, 1]);
        // One that is cancelled before its answer has begun is read out as well.
        const wait = Duration(milliseconds: 300);
        final early = FakeHttp((r) => answer(200, sseEvents('qwen_mt_clauses.sse'), first: wait));
        unawaited(QwenMt(endpoint, early).translate(request('Five', Lang.en)).listen(null).cancel());
        async.elapse(wait);
        QwenMt(endpoint, early).translate(request('Six', Lang.en)).listen(null);
        async.elapse(const Duration(seconds: 1));
        expect(early.requests.map((r) => r.connection), [1, 1]);
        expect((http.abandoned, early.abandoned), (0, 0));
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('an abandoned answer is read out for 3 s at most; one that failed is closed at once', () {
      fakeAsync((async) {
        final bodies = <StreamController<List<int>>>[];
        final http = FakeHttp((r) {
          final body = StreamController<List<int>>(onCancel: () => Future<void>.value()); // a future of this zone
          bodies.add(body);
          body.add(utf8.encode(sseEvents('qwen_mt_clauses.sse')[1]));
          return WireResponse(200, body.stream);
        });
        final mt = QwenMt(endpoint, http);
        // The service sends the first words and then nothing, and the try is cancelled.
        final abandoned = mt.translate(request('One', Lang.en)).listen(null);
        async.flushMicrotasks();
        unawaited(abandoned.cancel());
        async.elapse(const Duration(milliseconds: 2999));
        expect((bodies[0].hasListener, http.abandoned), (true, 0), reason: 'still read out');
        async.elapse(const Duration(milliseconds: 1));
        expect((bodies[0].hasListener, http.abandoned), (false, 1), reason: 'closed after 3 s');
        expect(async.pendingTimers, isEmpty);
        mt.translate(request('Two', Lang.en)).listen(null);
        async.flushMicrotasks();
        expect(http.requests.map((r) => r.connection), [1, 2], reason: 'the closed connection is not used again');
        // An error in the stream: the answer has failed, and nothing is read out.
        Object? error;
        mt.translate(request('Three', Lang.en)).listen(null, onError: (Object e) => error = e);
        async.flushMicrotasks();
        bodies[2].add(utf8.encode('data: {"error":{"code":"internal_error","message":"failed"}}\n\n'));
        async.flushMicrotasks();
        expect('$error', contains('internal_error'));
        expect((bodies[2].hasListener, http.abandoned), (false, 2));
        // One that fails while it is read out fails unseen.
        final late = mt.translate(request('Four', Lang.en)).listen(null);
        async.flushMicrotasks();
        unawaited(late.cancel());
        bodies[3].addError(const FormatException('broken (fake)'));
        async.flushMicrotasks();
        expect((bodies[3].hasListener, http.abandoned), (false, 3));
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('an answer that comes after the read-out time of a cancelled try is closed unread', () {
      fakeAsync((async) {
        final headers = Completer<WireResponse>();
        final body = StreamController<List<int>>(onCancel: () => Future<void>.value()); // a future of this zone
        final http = FakeHttp((r) => headers.future);
        unawaited(QwenMt(endpoint, http).translate(request('One', Lang.en)).listen(null).cancel());
        async.elapse(const Duration(seconds: 4)); // the 3 s have passed with no answer
        headers.complete(WireResponse(200, body.stream));
        async.flushMicrotasks();
        expect((body.hasListener, http.abandoned), (false, 1), reason: 'not read out with no bound left');
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('in a call, early translations dropped as the live text changes leave the one connection to the next', () {
      fakeAsync((async) {
        final http = FakeHttp((r) => answer(200, sseEvents('qwen_mt_clauses.sse'),
            first: const Duration(milliseconds: 150), gap: const Duration(milliseconds: 30)));
        // Live text every 400 ms: each holds still for the 300 ms that start an early translation,
        // and changes 100 ms later, before the service has begun to answer.
        final h = Harness(async, [Utterance('Are we meeting at the station tomorrow?', at: 1.0, seconds: 2.0)],
            speedups: const Speedups(), eosMs: 800, partialEveryMs: 400, translator: QwenMt(endpoint, http));
        h.start();
        h.run(10);
        h.stop();
        expect(h.memory.traces('early_translation').map((t) => t['reason']), List.filled(3, 'text_changed'));
        expect(http.requests.map((r) => r.connection), [1, 1, 1, 1], reason: 'three dropped, then the sentence');
        expect((http.opened, http.abandoned), (1, 0));
        expect(h.records.single['state'], 'played');
        h.drain();
      });
    });

    test('the translation is whole at [DONE]: it does not wait for the end of the body, which is still read out', () {
      fakeAsync((async) {
        final bodies = <StreamController<List<int>>>[];
        final http = FakeHttp((r) {
          final body = StreamController<List<int>>(onCancel: () => Future<void>.value()); // a future of this zone
          bodies.add(body);
          sseEvents('qwen_mt_clauses.sse').map(utf8.encode).forEach(body.add);
          return WireResponse(200, body.stream);
        });
        final mt = QwenMt(endpoint, http);
        bool translate(String text) {
          var done = false;
          mt.translate(request(text, Lang.en)).listen(null, onDone: () => done = true);
          async.flushMicrotasks();
          return done;
        }

        expect(translate('One'), isTrue, reason: 'not held up by the end of the body');
        expect(bodies[0].hasListener, isTrue, reason: 'still reading towards the end');
        expect(translate('Two'), isTrue);
        expect(http.requests.last.connection, 2, reason: 'the first connection is not free before its body has ended');
        unawaited(bodies[0].close());
        async.flushMicrotasks();
        expect(translate('Three'), isTrue);
        expect(http.requests.last.connection, 1, reason: 'free again once the body was read to its end');
        expect(async.pendingTimers, isEmpty, reason: 'no timer watches the reading');
      });
    });
  });

  group('the probe (tool/probe.dart)', () {
    // Codex BROKEN 7 of the diff check of fix round 1: the probe's "whole after" was the time of [DONE]. The stop
    // chunk comes at 300 ms and [DONE] at 821 ms (the 521 ms of `qwen-mt-flash` in P1b-2): both are logged, apart.
    test('the translator probe logs the stop chunk (whole) and [DONE] apart', () {
      fakeAsync((async) {
        final body = StreamController<List<int>>();
        final events = sseEvents('qwen_chat_flash.sse');
        final log = <String>[];
        unawaited(probeTranslator(QwenChat(endpoint, FakeHttp((r) => WireResponse(200, body.stream))),
            [request('我们明天下午在火车站见面。', Lang.zh)], (dir, text) => log.add(text), () => async.elapsed.inMilliseconds));
        for (final (ms, from, to) in [(100, 0, 5), (200, 5, 6), (521, 6, 8)]) {
          async.elapse(Duration(milliseconds: ms));
          events.sublist(from, to).map(utf8.encode).forEach(body.add);
          async.flushMicrotasks();
        }
        unawaited(body.close());
        async.elapse(const Duration(seconds: 3));
        expect(log, contains('TRANSLATION "We will meet at the railway station tomorrow afternoon.": first text after '
            '100 ms, whole (stop chunk) after 300 ms, [DONE] after 821 ms, usage 141/10'));
      });
    });

    // Codex BROKEN 12: the HTTP voice's answer would be logged whole, its audio with it.
    test('--cancel yes is taken only with the realtime voice', () {
      expect(optionError({'model': 'qwen3-tts-flash-realtime', 'cancel': 'yes'}), isNull);
      for (final model in ['qwen3.8-flash', 'qwen-mt-lite', 'qwen3-asr-flash-realtime']) {
        expect(optionError({'model': model, 'cancel': 'yes'}), contains('realtime voice only'), reason: model);
        expect(optionError({'model': model}), isNull, reason: model);
      }
    });
  });

  group('qwen3-asr-flash (re-hearing)', () {
    test('a WAV with the language pinned and figures as digits; the transcript back', () async {
      final http = FakeHttp((r) => answer(200, [fixture('qwen_asr_flash.json')]));
      final text = await QwenAsrFlash(endpoint, http).rehear(Uint8List(32000), pinned: Lang.zh);
      expect(text, '我们明天下午在车站见面。');
      final r = http.requests.single;
      expect(r.url.path, '/compatible-mode/v1/chat/completions');
      final body = r.json;
      expect(body['model'], 'qwen3-asr-flash');
      expect(body['stream'], false);
      expect(body['asr_options'], {'language': 'zh', 'enable_itn': true}, reason: 'top level, not extra_body');
      final msg = (body['messages'] as List<Object?>).single as JsonMap;
      final part = (msg['content'] as List<Object?>).single as JsonMap;
      expect(part['type'], 'input_audio');
      final audio = part['input_audio'] as JsonMap;
      expect(audio['format'], 'wav');
      final data = audio['data'] as String;
      expect(data, startsWith('data:audio/wav;base64,'));
      final wav = base64Decode(data.substring('data:audio/wav;base64,'.length));
      expect(ascii.decode(wav.sublist(0, 4)), 'RIFF');
      expect(wav.length, 44 + 32000);
    });

    // Item 5 of the P1b-2/3 fix round: a blank transcript is no speech, given as '' (the app ends the sentence
    // `off_pair` and does not ask again); it was an error.
    test('an empty transcript is a blank answer; a refusal is an error without the key', () async {
      for (final content in ['""', '"  "', '[]', '[{"text":""}]']) {
        final empty = FakeHttp((r) => answer(200, ['{"choices":[{"message":{"content":$content}}]}']));
        expect(await QwenAsrFlash(endpoint, empty).rehear(Uint8List(320), pinned: Lang.zh), '', reason: content);
      }
      final refused = FakeHttp((r) => answer(401, [fixture('compatible_error.json')]));
      Object? error;
      try {
        await QwenAsrFlash(endpoint, refused).rehear(Uint8List(320), pinned: Lang.en);
      } catch (e) {
        error = e;
      }
      expect('$error', allOf(contains('401'), contains('invalid_api_key'), isNot(contains(key))));
    });

    // Codex BROKEN 1 of the diff check of fix round 1: an answer with no transcript at all is a fault of the service,
    // not silence: an error, as before, so the stage asks again. A transcript that is there and blank stays ''.
    test('an answer with no transcript (no choice, message or content) is an error, not a blank', () async {
      for (final body in ['{}', '{"choices":[]}', '{"choices":[{}]}', '{"choices":[{"message":{}}]}',
          '{"choices":[{"message":{"content":null}}]}']) {
        Object? error;
        try {
          await QwenAsrFlash(endpoint, FakeHttp((r) => answer(200, [body]))).rehear(Uint8List(320), pinned: Lang.zh);
        } catch (e) {
          error = e;
        }
        expect(error, isA<ProviderError>(), reason: body);
      }
    });
  });
}
