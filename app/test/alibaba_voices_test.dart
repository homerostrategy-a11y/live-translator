import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import '../tool/chain/alibaba_set.dart';
import '../tool/chain/qwen_tts_realtime.dart';
import 'package:live_translator_2/providers/transport.dart';

import 'fakes/fake_wire.dart';
import 'fakes/harness.dart';

const String key = 'k3y-fake-0123456789abcdef';
const AlibabaEndpoint endpoint = AlibabaEndpoint(key);

/// The audio of one spoken clause, or the error that ended it.
class Heard {
  final List<List<int>> chunks = [];

  /// Empty chunks: the voice told the clause that it is busy ahead of it.
  int busy = 0;
  Object? error;
  bool done = false;

  List<int> get bytes => [for (final c in chunks) ...c];
}

Heard listen(Stream<Uint8List> s) {
  final h = Heard();
  s.listen((c) => c.isEmpty ? h.busy++ : h.chunks.add(c), onError: (Object e) => h.error = e,
      onDone: () => h.done = true);
  return h;
}

void main() {
  group('qwen3-tts-flash-realtime', () {
    final lines = fixtureLines('qwen_tts_realtime.jsonl');
    final answerLines = lines.where((l) {
      final t = l['type'] as String;
      return t.startsWith('response.') || t == 'input_text_buffer.committed';
    }).toList();

    /// A server that answers each commit with the fixture's response, unless [hold] is set.
    FakeSockets server({bool Function()? hold}) => FakeSockets()
      ..onOpen = (s) {
        s.serve(lines.first);
        s.onJson = (s, m) {
          switch (m['type']) {
            case 'session.update':
              s.serve(lines[1]);
            case 'input_text_buffer.commit':
              if (hold?.call() ?? false) {
                s.serve(answerLines.firstWhere((l) => l['type'] == 'response.audio.delta'));
              } else {
                answerLines.forEach(s.serve);
              }
            case 'session.finish':
              s.serve(lines.last);
              s.drop(code: 1000);
          }
        };
      };

    /// A healthy service: first audio 300 ms after a commit, then 100 ms of audio every 100 ms,
    /// and response.done when the clause's audio is out. 250 ms of audio per character.
    FakeSockets speakingService(FakeClock clock, List<(int, String)> committed) => FakeSockets()
      ..onOpen = (s) {
        final text = StringBuffer();
        s.onJson = (s, m) {
          switch (m['type']) {
            case 'session.update':
              s.serve({'type': 'session.updated'});
            case 'input_text_buffer.append':
              text.write(m['text']);
            case 'input_text_buffer.commit':
              final said = text.toString();
              text.clear();
              committed.add((clock.nowMs, said));
              final pieces = said.runes.length * 250 ~/ 100;
              for (var i = 0; i < pieces; i++) {
                Timer(Duration(milliseconds: 300 + i * 100), () {
                  if (!s.closed) s.serve({'type': 'response.audio.delta', 'delta': base64Encode(Uint8List(4800))});
                });
              }
              Timer(Duration(milliseconds: 300 + pieces * 100), () {
                if (!s.closed) s.serve({'type': 'response.done', 'response': {'status': 'completed'}});
              });
          }
        };
      };

    test('warm lines per output language: Ethan for Chinese, Cherry for English, kept between sentences', () {
      fakeAsync((async) {
        final sockets = server();
        final tts = QwenTtsRealtime(endpoint, open: sockets.open);
        var warm = false;
        unawaited(tts.warmUp().then((_) => warm = true));
        async.flushMicrotasks();
        expect(warm, isTrue);
        expect(tts.opens, 2);
        final settings = {
          for (final s in sockets.opened)
              (s.sent('session.update').single['session'] as Map<String, Object?>)['voice']:
                  s.sent('session.update').single['session'],
        };
        expect(settings['Ethan'], {'voice': 'Ethan', 'mode': 'commit', 'language_type': 'Chinese',
            'response_format': 'pcm', 'sample_rate': 24000});
        expect(settings['Cherry'], {'voice': 'Cherry', 'mode': 'commit', 'language_type': 'English',
            'response_format': 'pcm', 'sample_rate': 24000});
        expect(sockets.last.url.toString(),
            'wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3-tts-flash-realtime');

        // Two sentences into Chinese, three clauses: the same line answers them in order.
        final a = listen(tts.speak('我们明天下午，', Lang.zh));
        final b = listen(tts.speak('在车站见面吗？', Lang.zh));
        async.flushMicrotasks();
        final c = listen(tts.speak('好的。', Lang.zh));
        async.flushMicrotasks();
        for (final h in [a, b, c]) {
          expect(h.chunks, [
            [1, 2],
            [3, 4, 5, 6, 7, 8],
          ]);
          expect((h.done, h.error), (true, null));
        }
        final zhLine = sockets.opened.firstWhere((s) =>
            s.sent('session.update').single['session'] is Map<String, Object?> &&
            (s.sent('session.update').single['session'] as Map<String, Object?>)['voice'] == 'Ethan');
        expect(zhLine.sent('input_text_buffer.append').map((m) => m['text']), ['我们明天下午，', '在车站见面吗？', '好的。']);
        expect(zhLine.sent('input_text_buffer.commit'), hasLength(3));
        expect(tts.opens, 2, reason: 'no new connection between clauses or sentences');

        unawaited(tts.close());
        async.flushMicrotasks();
        expect(sockets.opened.every((s) => s.sent('session.finish').length == 1 && s.closed), isTrue);
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('a clause is sent only after the one before is answered', () {
      fakeAsync((async) {
        var holding = true;
        final sockets = server(hold: () => holding);
        final tts = QwenTtsRealtime(endpoint, open: sockets.open);
        final a = listen(tts.speak('第一句，', Lang.zh));
        final b = listen(tts.speak('第二句。', Lang.zh));
        async.flushMicrotasks();
        final s = sockets.single;
        expect(s.sent('input_text_buffer.append').map((m) => m['text']), ['第一句，']);
        expect(a.chunks, hasLength(1));
        holding = false;
        final firstDelta = answerLines.indexWhere((l) => l['type'] == 'response.audio.delta');
        answerLines.skip(firstDelta + 1).forEach(s.serve); // the rest of the first answer
        async.flushMicrotasks();
        expect(a.done, isTrue);
        expect(s.sent('input_text_buffer.append').map((m) => m['text']), ['第一句，', '第二句。']);
        expect(b.done, isTrue);
      });
    });

    test("a clause that waits for its line behind another sentence's clause keeps its first-audio deadline", () {
      fakeAsync((async) {
        final clock = FakeClock(async);
        final committed = <(int, String)>[];
        final sockets = speakingService(clock, committed);
        final tts = QwenTtsRealtime(endpoint, open: sockets.open);
        unawaited(tts.warmUp());
        async.flushMicrotasks();
        final tries = <String>[];
        final outcomes = <String, String>{};
        void run(String name, String clause)
            => unawaited(VoiceStage(() => tts.speak(clause, Lang.zh), const Duration(seconds: 2), clock,
                waitLimit: const Duration(seconds: 4),
                onChunk: (_) {},
                onAttempt: (n, outcome, ms, e) => tries.add('${clock.nowMs} $name try $n $outcome'))
            .result
            .then((o) => outcomes[name] = o));
        run('A', '我们明天下午三点在北门的车站见面好吗'); // 18 characters: 4.5 s of voice
        async.elapse(const Duration(milliseconds: 500));
        run('B', '好的。');
        async.elapse(const Duration(seconds: 20));
        expect(tries, ['300 A try 1 ok', '5100 B try 1 ok']);
        expect(outcomes, {'A': 'ok', 'B': 'ok'});
        expect(committed.map((c) => c.$1), [0, 4800], reason: "B is sent once, when A's answer is done");
        unawaited(tts.close());
        async.flushMicrotasks();
      });
    });

    test('a clause behind a line that never rests waits at most 4 s and its 2 s on each try, then ends', () {
      fakeAsync((async) {
        final clock = FakeClock(async);
        final tts = QwenTtsRealtime(endpoint, open: speakingService(clock, []).open);
        unawaited(tts.warmUp());
        async.flushMicrotasks();
        // Ten sentences a second apart on one ear, each of 13 characters: 32 chunks of 100 ms, 3.2 s of voice. The
        // line falls behind.
        final waited = <int, int>{}; // from the clause's start to its first audio, or to its end without audio
        final outcomes = <int, String>{};
        for (var i = 0; i < 10; i++) {
          final t0 = clock.nowMs;
          unawaited(VoiceStage(() => tts.speak('第$i句我们明天下午三点见面', Lang.zh), const Duration(seconds: 2), clock,
                  waitLimit: const Duration(seconds: 4), onChunk: (_) {}, onAttempt: (n, outcome, ms, e) {
            if (outcome == 'ok') waited[i] = clock.nowMs - t0;
          }).result.then((o) {
            outcomes[i] = o;
            waited[i] ??= clock.nowMs - t0;
          }));
          async.elapse(const Duration(seconds: 1));
        }
        async.elapse(const Duration(seconds: 60));
        expect(outcomes, hasLength(10));
        expect(waited.values.where((ms) => ms > 2 * (4000 + 2000)), isEmpty, reason: '$waited');
        expect([outcomes[0], outcomes[1]], ['ok', 'ok'], reason: 'a short wait behind a working line keeps its voice');
        unawaited(tts.close());
        async.flushMicrotasks();
      });
    });

    // Fix round 1, point 1: the line takes [openMs] to open and 400 ms more to answer its settings (the wire logs of
    // P1b-5: 1.2 to 1.7 s, and about 0.4 s); the first commit is never answered, every later one gets its first audio
    // 700 ms after it. [settings] false: the settings are never answered.
    FakeSockets slowService(FakeClock clock, List<int> commits, {bool settings = true}) => FakeSockets()
      ..onOpen = (s) => s.onJson = (s, m) {
            if (m['type'] == 'session.update' && settings) {
              Timer(const Duration(milliseconds: 400), () => s.serve({'type': 'session.updated'}));
            }
            if (m['type'] != 'input_text_buffer.commit') return;
            commits.add(clock.nowMs);
            if (commits.length == 1) return;
            Timer(const Duration(milliseconds: 700), () {
              s.serve({'type': 'response.audio.delta', 'delta': base64Encode(Uint8List(4800))});
              s.serve({'type': 'response.done', 'response': {'status': 'completed'}});
            });
          };
    SocketOpener after(int openMs, FakeSockets sockets) => (u, h) async {
          await Future<void>.delayed(Duration(milliseconds: openMs));
          return sockets.open(u, h);
        };

    // 1,200 and 1,700 ms: the wire logs' range. 3,000 ms: the retry sends at 3,400 ms of its 4 s bound and gets its
    // first audio at 4,100, past the bound: its 2 s count from the send.
    for (final openMs in [1200, 1700, 3000]) {
      test('a retry on a new line has its 2 s from its send, and the next sentence uses the line (opens in $openMs ms)',
          () {
        fakeAsync((async) {
          final clock = FakeClock(async);
          final commits = <int>[];
          final tts = QwenTtsRealtime(endpoint, open: after(openMs, slowService(clock, commits)));
          unawaited(tts.warmUp());
          async.elapse(const Duration(seconds: 10));
          final tries = <String>[];
          String? result;
          void sentence(String name) =>
              unawaited(VoiceStage(() => tts.speak('谢谢。', Lang.en), const Duration(seconds: 2),
                  clock, waitLimit: const Duration(seconds: 4), onChunk: (_) {},
                  onAttempt: (n, outcome, ms, e) => tries.add('$name try $n $outcome $ms'))
              .result.then((o) => result = o));
          sentence('1');
          async.elapse(Duration(seconds: openMs < 3000 ? 6 : 8)); // at 3,000 ms the retry's audio comes at 6,100
          // Try 1: sent on the warm line at once, no answer: 2,000 ms. Try 2: its line opens in [openMs], takes its
          // settings in 400 more, and the first audio comes 700 ms after the send.
          expect(tries, ['1 try 1 timeout 2000', '1 try 2 ok ${openMs + 400 + 700}']);
          expect(result, 'ok');
          sentence('2'); // 6 s (8 s) later: the retry's line is open, its first try gets audio 700 ms after its send
          async.elapse(const Duration(seconds: 6));
          expect(tries.last, '2 try 1 ok 700');
          expect(tts.opens, 3, reason: 'the two warm lines and one for the retry');
          unawaited(tts.close());
          async.flushMicrotasks();
        });
      });
    }

    test('a line that never takes its settings: each try waits 4 s for it, then the sentence is text only', () {
      fakeAsync((async) {
        final clock = FakeClock(async);
        final commits = <int>[];
        final tts = QwenTtsRealtime(endpoint, open: after(1200, slowService(clock, commits, settings: false)));
        final tries = <String>[];
        String? result;
        unawaited(VoiceStage(() => tts.speak('谢谢。', Lang.en), const Duration(seconds: 2), clock,
                waitLimit: const Duration(seconds: 4), onChunk: (_) {},
                onAttempt: (n, outcome, ms, e) => tries.add('${clock.nowMs} try $n $outcome $ms'))
            .result.then((o) => result = o));
        async.elapse(const Duration(seconds: 9));
        // Each try ends at the bound, 4 s from its start; the second waits for the same line. The voicing makes a
        // `timeout` text only (voicing.dart).
        expect(tries, ['4000 try 1 timeout 4000', '8000 try 2 timeout 4000']);
        expect(result, 'timeout');
        expect([tts.opens, commits], [1, <int>[]], reason: 'the opening line is left to the next try, nothing sent');
        unawaited(tts.close());
        async.flushMicrotasks();
      });
    });

    test('Stop while the line opens cancels the voice at once, with no try ended', () {
      fakeAsync((async) {
        final clock = FakeClock(async);
        final commits = <int>[];
        final tts = QwenTtsRealtime(endpoint, open: after(1700, slowService(clock, commits)));
        final tries = <String>[];
        String? result;
        final stage = VoiceStage(() => tts.speak('谢谢。', Lang.en), const Duration(seconds: 2), clock,
            waitLimit: const Duration(seconds: 4), onChunk: (_) {},
            onAttempt: (n, outcome, ms, e) => tries.add('try $n $outcome $ms'));
        unawaited(stage.result.then((o) => result = o));
        async.elapse(const Duration(milliseconds: 2050)); // the line is open; its settings are answered at 2,100
        stage.cancel();
        unawaited(tts.close());
        async.flushMicrotasks();
        expect([result, tries], ['cancelled', <String>[]], reason: 'cancelled at 2,050 ms, before any try ended');
        async.elapse(const Duration(seconds: 5));
        expect([tries, commits], [<String>[], <int>[]]);
      });
    });

    // Fix round 2 (`reviews/p1b-5-fixes-decision.md`), items A to C: the voice's wait.
    void run(String name, String clause, FakeClock clock, QwenTtsRealtime tts, List<String> tries,
            Map<String, String> results) =>
        unawaited(VoiceStage(() => tts.speak(clause, Lang.en), const Duration(seconds: 2), clock,
                waitLimit: const Duration(seconds: 4), onChunk: (_) {},
                onAttempt: (n, outcome, ms, e) => tries.add('$name try $n $outcome $ms'))
            .result.then((o) => results[name] = o));

    test('A: a clause sent after its try\'s first 4 s has its 2 s from the send (Codex\'s case)', () {
      fakeAsync((async) {
        final clock = FakeClock(async);
        final commits = <int>[];
        final audio = {'type': 'response.audio.delta', 'delta': base64Encode(Uint8List(4800))};
        const done = {'type': 'response.done', 'response': {'status': 'completed'}};
        // The clause ahead, X, is answered for 5.5 s: a message every 100 ms (the busy signal to the clause behind),
        // response.done at 5,500. Every later commit: its first audio and response.done 700 ms after it.
        final sockets = FakeSockets()
          ..onOpen = (s) => s.onJson = (s, m) {
                if (m['type'] == 'session.update') s.serve({'type': 'session.updated'});
                if (m['type'] != 'input_text_buffer.commit') return;
                commits.add(clock.nowMs);
                void at(int ms, Map<String, Object?> e) => Timer(Duration(milliseconds: ms), () => s.serve(e));
                if (commits.length == 1) {
                  for (var t = 100; t < 5500; t += 100) {
                    at(t, audio);
                  }
                  at(5500, done);
                } else {
                  at(700, audio);
                  at(700, done);
                }
              };
        final tts = QwenTtsRealtime(endpoint, open: sockets.open);
        unawaited(tts.warmUp());
        async.flushMicrotasks();
        final tries = <String>[], results = <String, String>{};
        final x = listen(tts.speak('第一句很长。', Lang.en));
        run('Y', '谢谢。', clock, tts, tries, results);
        async.elapse(const Duration(seconds: 10));
        // Y waits behind X from 0 ms: the busy signals re-arm its 2 s only in its first 4 s, the last at 3,900 (to
        // 5,900). X is done at 5,500 and Y is sent then: 2 s from the send, to 7,500. Its first audio at 5,500 + 700 =
        // 6,200 ms: ok on its first try. (Before the fix it timed out at 5,900 and its line was closed.)
        expect(x.done, isTrue);
        expect(commits, [0, 5500]);
        expect(tries, ['Y try 1 ok 6200']);
        expect(results, {'Y': 'ok'});
        expect([tts.opens, sockets.opened.where((s) => s.closed).length], [2, 0], reason: 'no line is closed');
        unawaited(tts.close());
        async.flushMicrotasks();
      });
    });

    // Item B: the first commit is never answered, every later one gets its first audio (and response.done) 700 ms
    // after it; a line opens in 1,700 ms and takes its settings 400 ms later (slowService, after).
    test("B: a retry that joins the queue while the line opens holds its wait to its 4 s (Antigravity's case)", () {
      fakeAsync((async) {
        final clock = FakeClock(async);
        final commits = <int>[];
        final tts = QwenTtsRealtime(endpoint, open: after(1700, slowService(clock, commits)));
        unawaited(tts.warmUp());
        async.elapse(const Duration(seconds: 10));
        final start = clock.nowMs;
        final tries = <String>[], results = <String, String>{};
        run('A', '谢谢。', clock, tts, tries, results);
        async.elapse(const Duration(seconds: 1));
        run('B', '好的。', clock, tts, tries, results);
        async.elapse(const Duration(seconds: 10));
        // From A's start (0):
        // -     0  A try 1 sent on the warm line: commit 1, never answered. B is asked for at 1,000, behind A: its 2 s
        //          to 3,000.
        // - 2,000  A try 1 times out (2 s from its send) and its line is closed. B takes the line up and opens a new
        //          one: its wait held to its 4 s (to 5,000). A try 2 starts and joins the queue while the line opens:
        //          its wait held to 2,000 + 4,000 = 6,000 (before the fix it had its 2 s, to 4,000).
        // - 3,700  the line is open; 4,100 it takes its settings and B is sent: commit 2, its 2 s to 6,100.
        // - 4,800  B's first audio and response.done: B try 1 ok after 4,800 - 1,000 = 3,800 ms. The busy signal
        //          re-arms A's 2 s (to 6,800); A is sent: commit 3, 2 s from it to 6,800.
        // - 5,500  A's first audio: A try 2 ok after 5,500 - 2,000 = 3,500 ms.
        expect([for (final c in commits) c - start], [0, 4100, 4800]);
        expect(tries, ['A try 1 timeout 2000', 'B try 1 ok 3800', 'A try 2 ok 3500']);
        expect(results, {'A': 'ok', 'B': 'ok'});
        expect(tts.opens, 3, reason: 'the two warm lines and the one B opened');
        unawaited(tts.close());
        async.flushMicrotasks();
      });
    });

    test('B: a clause queued behind the one that opens the line holds its wait to its 4 s', () {
      fakeAsync((async) {
        final clock = FakeClock(async);
        final commits = <int>[];
        final tts = QwenTtsRealtime(endpoint, open: after(1700, slowService(clock, commits)));
        unawaited(tts.warmUp());
        async.elapse(const Duration(seconds: 10));
        final start = clock.nowMs;
        final tries = <String>[], results = <String, String>{};
        run('A', '谢谢。', clock, tts, tries, results);
        async.elapse(const Duration(milliseconds: 500));
        run('B', '好的。', clock, tts, tries, results);
        async.elapse(const Duration(milliseconds: 500));
        run('C', '是的。', clock, tts, tries, results);
        async.elapse(const Duration(seconds: 10));
        // From A's start (0), as above: A's commit 1 is never answered; B (asked at 500) and C (at 1,000) wait behind
        // it, their 2 s to 2,500 and 3,000.
        // - 2,000  A try 1 times out and its line is closed. B takes the line up and opens a new one: B's wait held
        //          to 4,500. C, queued behind B, is told the line opens: held to 1,000 + 4,000 = 5,000 (before the
        //          fix it timed out at 3,000). A try 2 joins: held to 6,000.
        // - 4,100  the line takes its settings; B is sent (commit 2). 4,800: B's audio, B try 1 ok after 4,300 ms; the
        //          busy signal re-arms C and A to 6,800; C is sent (commit 3).
        // - 5,500  C's audio, C try 1 ok after 4,500 ms; A is sent (commit 4). 6,200: A try 2 ok after 4,200 ms.
        expect([for (final c in commits) c - start], [0, 4100, 4800, 5500]);
        expect(tries, ['A try 1 timeout 2000', 'B try 1 ok 4300', 'C try 1 ok 4500', 'A try 2 ok 4200']);
        expect(results, {'A': 'ok', 'B': 'ok', 'C': 'ok'});
        expect(tts.opens, 3);
        unawaited(tts.close());
        async.flushMicrotasks();
      });
    });

    test('C: a commit whose send throws fails its clause with its voice error, and nothing escapes', () {
      fakeAsync((async) {
        final escaped = <Object>[];
        runZonedGuarded(() {
          final clock = FakeClock(async);
          var commits = 0;
          // The first commit's send throws; every later one is answered at once.
          final sockets = FakeSockets()
            ..onOpen = (s) => s.onJson = (s, m) {
                  if (m['type'] == 'session.update') s.serve({'type': 'session.updated'});
                  if (m['type'] != 'input_text_buffer.commit') return;
                  if (++commits == 1) throw StateError('the line broke at the commit (fake)');
                  s.serve({'type': 'response.audio.delta', 'delta': base64Encode(Uint8List(4800))});
                  s.serve({'type': 'response.done', 'response': {'status': 'completed'}});
                };
          final tts = QwenTtsRealtime(endpoint, open: sockets.open);
          final tries = <String>[], errors = <Object?>[];
          String? result;
          unawaited(VoiceStage(() => tts.speak('谢谢。', Lang.en), const Duration(seconds: 2), clock,
                  waitLimit: const Duration(seconds: 4), onChunk: (_) {}, onAttempt: (n, outcome, ms, e) {
            tries.add('try $n $outcome $ms');
            errors.add(e);
          }).result.then((o) => result = o));
          async.elapse(const Duration(seconds: 3));
          // Try 1's commit fails at once: its voice error, and its line is closed; the stage asks once more, on a
          // new line, and gets audio at once.
          expect(tries, ['try 1 error 0', 'try 2 ok 0']);
          expect(errors.first, isA<ProviderError>());
          expect('${errors.first}', contains('the line broke at the commit'));
          expect([result, tts.opens, sockets.opened.first.closedByClient], ['ok', 2, true]);
          unawaited(tts.close());
          async.flushMicrotasks();
        }, (e, _) => escaped.add(e));
        async.flushMicrotasks();
        expect(escaped, isEmpty, reason: 'no error escapes (before the fix: a StateError, the send after the close)');
      });
    });

    test('lines still opening when the voice is closed are closed as soon as they open, or at once', () {
      fakeAsync((async) {
        var answerSettings = true;
        final sockets = FakeSockets()
          ..onOpen = (s) => s.onJson = (s, m) {
                if (m['type'] == 'session.update' && answerSettings) s.serve({'type': 'session.updated'});
              };
        Future<WireSocket> slow(Uri u, Map<String, String> h) async {
          await Future<void>.delayed(const Duration(milliseconds: 300));
          return sockets.open(u, h);
        }

        // Closed while both sockets are connecting.
        final tts = QwenTtsRealtime(endpoint, open: slow);
        Object? warm;
        unawaited(tts.warmUp().catchError((Object e) => warm = e));
        async.elapse(const Duration(milliseconds: 100));
        unawaited(tts.close());
        async.elapse(const Duration(seconds: 1));
        expect(sockets.opened, hasLength(2));
        expect(sockets.opened.every((s) => s.closedByClient), isTrue);
        expect(sockets.opened.every((s) => s.sent('session.update').isEmpty), isTrue,
            reason: 'nothing sent on a line closed');
        expect('$warm', contains('closed'));

        // Closed while both wait for the answer to their settings, which never comes.
        answerSettings = false;
        final tts2 = QwenTtsRealtime(endpoint, open: sockets.open);
        unawaited(tts2.warmUp().catchError((Object e) {}));
        async.flushMicrotasks();
        expect(sockets.opened.skip(2).map((s) => s.closed), [false, false]);
        unawaited(tts2.close());
        async.flushMicrotasks();
        expect(sockets.opened.skip(2).map((s) => s.closedByClient), [true, true]);
        expect(async.pendingTimers, isEmpty, reason: "no 10 s wait for the settings' answer is left");
      });
    });

    test('a clause cancelled while answered closes its line; the next clause opens a new one', () {
      fakeAsync((async) {
        var holding = true;
        final sockets = server(hold: () => holding);
        final tts = QwenTtsRealtime(endpoint, open: sockets.open);
        final sub = tts.speak('第一句，', Lang.zh).listen((_) {});
        async.flushMicrotasks();
        unawaited(sub.cancel());
        async.flushMicrotasks();
        expect(sockets.single.closedByClient, isTrue);
        holding = false;
        final b = listen(tts.speak('第二句。', Lang.zh));
        async.flushMicrotasks();
        expect(tts.opens, 2);
        expect(b.done, isTrue);
        expect(b.bytes, hasLength(8));
      });
    });

    test('a clause whose commit gets no event at all ends at the stall bound, and its line is closed', () {
      fakeAsync((async) {
        final sockets = FakeSockets()
          ..onOpen = (s) => s.onJson = (s, m) {
                if (m['type'] == 'session.update') s.serve({'type': 'session.updated'}); // and nothing to a commit
              };
        final tts = QwenTtsRealtime(endpoint, open: sockets.open);
        final heard = listen(tts.speak('第二句。', Lang.zh));
        async.elapse(const Duration(milliseconds: 9900));
        expect(sockets.last.sent('input_text_buffer.commit'), hasLength(1));
        expect((heard.done, heard.error), (false, null));
        async.elapse(const Duration(milliseconds: 200));
        expect('${heard.error}', contains('stalled'));
        expect(sockets.last.closedByClient, isTrue);
        unawaited(tts.close());
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('a response that failed fails its clause, and the provider ids stay inside the adapter', () {
      fakeAsync((async) {
        final sockets = server(hold: () => true);
        final tts = QwenTtsRealtime(endpoint, open: sockets.open);
        final heard = listen(tts.speak('一。', Lang.zh));
        async.flushMicrotasks();
        sockets.last.serve({
          'type': 'response.done',
          'response': {
            'status': 'failed',
            'id': 'resp_7',
            'conversation_id': 'conv_3',
            'status_details': {'type': 'failed', 'error': {'code': 'InternalError', 'message': 'try again'}},
          },
        });
        async.flushMicrotasks();
        expect(heard.error, isA<ProviderError>(), reason: 'not ended as if it had been answered');
        expect('${heard.error}', contains('InternalError'));
        expect('${heard.error}', allOf(isNot(contains('resp_7')), isNot(contains('conv_3'))));
        expect(heard.done, isTrue);
        unawaited(tts.close());
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('a line that fails or stalls fails its clause and opens again; never the key', () {
      fakeAsync((async) {
        var holding = true;
        final sockets = server(hold: () => holding);
        final tts = QwenTtsRealtime(endpoint, open: sockets.open);
        final dropped = listen(tts.speak('一。', Lang.zh));
        async.flushMicrotasks();
        sockets.last.drop(code: 1011, reason: 'server error');
        async.flushMicrotasks();
        expect('${dropped.error}', contains('1011'));

        final errored = listen(tts.speak('二。', Lang.zh));
        async.flushMicrotasks();
        sockets.last.serve({'event_id': 'event_x', 'type': 'error',
            'error': {'code': 'InvalidParameter', 'message': 'bad text $key'}});
        async.flushMicrotasks();
        expect('${errored.error}', allOf(contains('InvalidParameter'), isNot(contains(key))));

        final stalled = listen(tts.speak('三。', Lang.zh));
        async.elapse(const Duration(seconds: 11));
        expect('${stalled.error}', contains('stalled'));
        expect(sockets.last.closedByClient, isTrue);
        expect(tts.opens, 3);

        holding = false;
        final ok = listen(tts.speak('四。', Lang.zh));
        async.flushMicrotasks();
        expect((ok.done, tts.opens), (true, 4));

        final refused = FakeSockets()
          ..failNext = 1
          ..failText = 'refused for $key';
        final cold = listen(QwenTtsRealtime(endpoint, open: refused.open).speak('五。', Lang.en));
        async.flushMicrotasks();
        expect('${cold.error}', allOf(contains('refused'), isNot(contains(key))));
        unawaited(tts.close());
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
      });
    });
  });

  test('the set shares one HTTP client for the call and closes it at the end', () {
    final http = FakeHttp((r) => answer(200, const []));
    final set = AlibabaSet(endpoint, http: http);
    expect(set.voice, isA<QwenTtsRealtime>());
    expect(set.prices.models,
        {'recognizer': 'qwen3-asr-flash-realtime', 'rehear': 'qwen3-asr-flash', 'translator': 'qwen-mt-lite',
            'voice': 'qwen3-tts-flash-realtime'});
    expect(set.setup, {'recognizer_end_of_sentence_ms': 400, 'endpoint_host': 'dashscope.aliyuncs.com'});
    expect(http.closes, 0);
    set.close();
    expect(http.closes, 1);
    expect(() => AlibabaSet(endpoint, translator: 'gpt-x', http: http), throwsArgumentError);
    // P1b-5: the losers of the speed gate are no longer the app's (the task recognizers are tool code).
    expect(() => AlibabaSet(endpoint, recognizer: 'fun-asr-realtime', http: http), throwsArgumentError);
    expect(() => AlibabaSet(endpoint, recognizer: 'qwen-audio-3.1-asr-flash-streaming', http: http),
        throwsArgumentError);
    expect(() => AlibabaSet(endpoint, voice: 'qwen3-tts-flash', http: http), throwsArgumentError);
    expect(AlibabaSet(endpoint, endOfSentenceMs: 300, http: http).setup['recognizer_end_of_sentence_ms'], 300);
  });
}

extension on FakeSockets {
  FakeSocket get single => opened.single;
}
