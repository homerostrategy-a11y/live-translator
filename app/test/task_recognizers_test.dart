/// The two recognizers of the DashScope duplex task protocol (`fun-asr-realtime` and
/// `qwen-audio-3.1-asr-flash-streaming`), tool code since P1b-5 (8 Dec 2026): their tests moved here from
/// `alibaba_recognizers_test.dart` and `refusal_test.dart`, unchanged but for the HTTP voice's part of the last one,
/// which left with that voice. Fakes and fake time only.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';

import '../tool/dashscope_task.dart';
import '../tool/fun_asr_realtime.dart';
import '../tool/qwen_audio_asr_streaming.dart';
import '../tool/replay_stages.dart';
import 'fakes/fake_wire.dart';
import 'fakes/json_map.dart';

const String key = 'k3y-fake-0123456789abcdef';
const AlibabaEndpoint endpoint = AlibabaEndpoint(key);
const String denied = 'Access denied, please make sure your account is in good standing.';

class _NoRehear implements Rehearer {
  final List<Lang> pinned = [];

  @override
  Future<String> rehear(Uint8List pcm16, {required Lang pinned}) async {
    this.pinned.add(pinned);
    return '再听一次';
  }
}

/// 100 ms frames of silence from session sample [from].
List<MicFrame> frames(int from, int count)
    => [for (var i = 0; i < count; i++) MicFrame(Uint8List(3200), from + i * 1600)];

/// Connects on fake time and collects the connection's events.
({RecognizerConnection conn, List<RecognizerEvent> events}) connect(FakeAsync async, Recognizer r, int firstSample) {
  RecognizerConnection? conn;
  Object? error;
  unawaited(r.connect(firstSample: firstSample).then<void>((c) => conn = c, onError: (Object e) => error = e));
  async.flushMicrotasks();
  if (error != null) throw error!;
  final events = <RecognizerEvent>[];
  conn!.events.listen(events.add);
  return (conn: conn!, events: events);
}

Object? connectError(FakeAsync async, Recognizer r, {Duration wait = Duration.zero}) {
  Object? error;
  unawaited(r.connect(firstSample: 0).then<void>((_) {}, onError: (Object e) => error = e));
  async.elapse(wait);
  return error;
}

void main() {

  group('DashScope task recognizers', () {
    FakeSockets taskServer(List<Map<String, Object?>> lines) => FakeSockets()
      ..onOpen = (s) => s.onJson = (s, m) {
            final action = (m['header'] as JsonMap)['action'];
            if (action == 'run-task') s.serve(lines.first);
            if (action == 'finish-task') {
              s.serve(lines.last);
              s.drop(code: 1000);
            }
          };

    test('qwen-audio-3.1-asr-flash-streaming: run-task, binary audio, sentences and tokens', () {
      fakeAsync((async) {
        final lines = fixtureLines('qwen_audio_asr_streaming.jsonl');
        final sockets = taskServer(lines);
        final rec =
            QwenAudioAsrStreaming(endpoint, rehearer: _NoRehear(), open: sockets.open, taskId: () => 'task-0001');
        final c = connect(async, rec, 16000);
        final s = sockets.last;
        expect(s.url.toString(), 'wss://dashscope.aliyuncs.com/api-ws/v1/inference');
        expect(s.headers['Authorization'], 'Bearer $key');
        final run = s.sentJson.single;
        expect(run['header'], {'action': 'run-task', 'task_id': 'task-0001', 'streaming': 'duplex'});
        final payload = run['payload'] as Map<String, Object?>;
        expect(payload['task_group'], 'audio');
        expect(payload['task'], 'asr');
        expect(payload['function'], 'recognition');
        expect(payload['model'], 'qwen-audio-3.1-asr-flash-streaming');
        expect(payload['input'], <String, Object?>{});
        expect(payload['parameters'], {
          'format': 'pcm',
          'sample_rate': 16000,
          'max_sentence_silence': 400,
          'heartbeat': true,
          'language_hints': ['zh', 'en'],
        });

        for (final f in frames(16000, 80)) {
          c.conn.send(f);
        }
        expect(s.sentBytes, hasLength(80));
        // Real events (7 Dec 2026): an empty sentence over the first 780 ms of silence, then the two clips.
        for (final e in lines.skip(1).take(6)) {
          s.serve(e);
        }
        async.flushMicrotasks();
        expect(c.events.whereType<PartialText>().map((p) => (p.text, p.startSample)),
            [('Meet me in', 16000 + 1100 * 16), ('在博尔顿见我', 16000 + 5170 * 16)]);
        final finals = c.events.whereType<FinalSentence>().toList();
        expect(finals.map((f) => (f.text, f.startSample, f.endSample, f.label)), [
          ('', 16000, 16000 + 780 * 16, null),
          ('Meet me in Bolton. ', 16000 + 1100 * 16, 16000 + 2300 * 16, null),
          ('在波尔顿燕窝。', 16000 + 5170 * 16, 16000 + 7330 * 16, null),
        ]);
        expect(finals.map((f) => (f.usage?.inputTokens, f.usage?.outputTokens)), [(null, null), (19, 4), (34, 5)],
            reason: 'the task reports its usage so far (53 and 9 at the end); each final carries its own share');

        unawaited(c.conn.close());
        async.flushMicrotasks();
        expect(s.sentJson.last, {
          'header': {'action': 'finish-task', 'task_id': 'task-0001', 'streaming': 'duplex'},
          'payload': {'input': <String, Object?>{}},
        });
        expect(c.events.whereType<ConnectionClosed>(), isEmpty);
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('task-finished ends the connection at once, even when the server leaves the socket open', () {
      fakeAsync((async) {
        final lines = fixtureLines('fun_asr_realtime.jsonl');
        final sockets = FakeSockets()
          ..onOpen = (s) => s.onJson = (s, m) {
                final action = (m['header'] as JsonMap)['action'];
                if (action == 'run-task') s.serve(lines.first);
                if (action == 'finish-task') s.serve(lines.last); // and the socket stays open
              };
        final c = connect(async, FunAsrRealtime(endpoint, rehearer: _NoRehear(), open: sockets.open), 0);
        var closed = false;
        unawaited(c.conn.close().then((_) => closed = true));
        async.flushMicrotasks();
        expect(closed, isTrue, reason: 'Stop does not wait 2 s for the server to close');
        expect(sockets.last.closedByClient, isTrue);
        expect(c.events.whereType<ConnectionClosed>(), isEmpty);
      });
    });

    test('fun-asr-realtime: its parameters, no tokens, and silence to end a sentence by hand', () {
      fakeAsync((async) {
        final lines = fixtureLines('fun_asr_realtime.jsonl');
        final sockets = taskServer(lines);
        final rec = FunAsrRealtime(endpoint, rehearer: _NoRehear(), open: sockets.open, taskId: () => 'task-0002');
        expect(rec.setup, {'recognizer_end_of_sentence_ms': 400});
        final c = connect(async, rec, 0);
        final s = sockets.last;
        expect((s.sentJson.single['payload'] as JsonMap)['parameters'], {
          'format': 'pcm',
          'sample_rate': 16000,
          'semantic_punctuation_enabled': false,
          'max_sentence_silence': 400,
          'heartbeat': true,
        });
        for (final f in frames(0, 40)) {
          c.conn.send(f);
        }
        c.conn.commit(); // 4 s in: 600 ms of silence (400 ms wait + 200 ms)
        for (final f in frames(64000, 60)) {
          c.conn.send(f);
        }
        expect(s.sentBytes, hasLength(106));
        expect(s.sentBytes.skip(40).take(6).every((b) => b.length == 3200 && b.every((x) => x == 0)), isTrue);
        // Real events (7 Dec 2026, run f5 of P1b-1's rest: turn 1 (en), 2 s, turn 2 (zh) on one connection, 1 s of
        // lead; ids replaced), as if the silence had gone in 4 s into that run. The first 780 ms end as an empty
        // sentence; English text ends with a space; no language label, no `heartbeat` field.
        for (final e in lines.skip(1).take(lines.length - 2)) {
          s.serve(e);
        }
        async.flushMicrotasks();
        expect(c.events.whereType<PartialText>().map((p) => (p.text, p.startSample, p.label)), [
          ('Are we', 780 * 16, null),
          ('Are we meeting at the station', 1060 * 16, null),
          ('我们明天下午', 5000 * 16, null),
        ]);
        final finals = c.events.whereType<FinalSentence>().toList();
        expect(finals.map((f) => (f.text, f.startSample, f.endSample, f.usage, f.label)), [
          ('', 0, 780 * 16, null, null),
          ('Are we meeting at the station tomorrow afternoon? ', 1060 * 16, 3580 * 16, null, null),
          ('我们明天下午在车站见面。', 5000 * 16, 8440 * 16, null, null), // 600 ms of added silence come off
        ]);
      });
    });

    test('a failed task closes the connection without showing the key', () {
      fakeAsync((async) {
        final sockets = taskServer(fixtureLines('qwen_audio_asr_streaming.jsonl'));
        final c = connect(async, QwenAudioAsrStreaming(endpoint, rehearer: _NoRehear(), open: sockets.open), 0);
        sockets.last.serve(fixtureLines('task_failed.jsonl').single);
        async.flushMicrotasks();
        final reason = (c.events.single as ConnectionClosed).reason;
        expect(reason, allOf(contains('CLIENT_ERROR'), isNot(contains(key))));
        expect(sockets.last.closedByClient, isTrue);

        final failing = FakeSockets()
          ..onOpen = (s) => s.onJson = (s, m) => s.serve(fixtureLines('task_failed.jsonl').single);
        final error = connectError(async, FunAsrRealtime(endpoint, rehearer: _NoRehear(), open: failing.open));
        expect('$error', allOf(contains('CLIENT_ERROR'), isNot(contains(key))));
      });
    });

    test('each task gets a new id of 32 hexadecimal digits', () {
      final a = randomTaskId();
      expect(a, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(randomTaskId(), isNot(a));
    });
  });

  group('Refusals', () {
    test('fun-asr-realtime: task-failed right after task-started closes the connection with the refusal', () {
      fakeAsync((async) {
        final lines = fixtureLines('fun_asr_realtime_refused.jsonl');
        final sockets = FakeSockets()..onOpen = (s) => s.onJson = (s, m) => lines.forEach(s.serve);
        RecognizerConnection? conn;
        unawaited(FunAsrRealtime(endpoint, rehearer: _NoRehear(), open: sockets.open, taskId: () => 'task-0001')
            .connect(firstSample: 0)
            .then((c) => conn = c));
        async.flushMicrotasks();
        final events = <RecognizerEvent>[];
        conn!.events.listen(events.add);
        async.flushMicrotasks();
        final closed = events.single as ConnectionClosed;
        expect('${closed.refusal}', 'Arrearage: $denied');
        expect(closed.reason, 'Arrearage: $denied');
      });
    });

    test('fun-asr-realtime: a code that is not on the list stays an error as before', () {
      fakeAsync((async) {
        final failed = FakeSockets()
          ..onOpen = (s) => s.onJson = (s, m) {
                s.serve(fixtureLines('fun_asr_realtime_refused.jsonl').first);
                s.serve(fixtureLines('task_failed.jsonl').single);
              };
        RecognizerConnection? conn;
        unawaited(FunAsrRealtime(endpoint, rehearer: _NoRehear(), open: failed.open).connect(firstSample: 0)
            .then((c) => conn = c));
        async.flushMicrotasks();
        final events = <RecognizerEvent>[];
        conn!.events.listen(events.add);
        async.flushMicrotasks();
        final closed = events.single as ConnectionClosed;
        expect(closed.refusal, isNull);
        expect(closed.reason, startsWith('task failed: CLIENT_ERROR request timeout'));
        async.elapse(const Duration(seconds: 15));
      });
    });
  });

  // Fix round 1, point 4: `replay.dart --recognizer NAME --live` builds the two task recognizers from `tool/`, with
  // their prices and their end-of-sentence silence in `session_start`; the other stages stay the set's.
  for (final name in ['fun-asr-realtime', 'qwen-audio-3.1-asr-flash-streaming']) {
    test('a live replay with --recognizer $name runs it on the task protocol', () {
      fakeAsync((async) {
        final sockets = FakeSockets()
          ..onOpen = (s) => s.onJson = (s, m) {
                if ((m['header'] as JsonMap)['action'] == 'run-task') s.serve({'header': {'event': 'task-started'}});
              };
        final http = FakeHttp((_) => throw StateError('no request expected'));
        final live = liveStages(endpoint, {'recognizer': name, 'translator': 'qwen-mt-lite', 'live': 'yes'}, 600,
            http: http, open: sockets.open);
        expect(live.prices.models, {'recognizer': name, 'rehear': 'qwen3-asr-flash', 'translator': 'qwen-mt-lite'});
        expect(live.setup, {'recognizer_end_of_sentence_ms': 600, 'endpoint_host': 'dashscope.aliyuncs.com'});
        expect(live.voice, isNull, reason: 'no --voice: the fake');
        final c = connect(async, live.recognizer!, 0);
        final run = sockets.opened.single.sentJson.single;
        expect([sockets.opened.single.url.toString(), (run['payload'] as JsonMap)['model']],
            ['wss://dashscope.aliyuncs.com/api-ws/v1/inference', name]);
        expect(((run['payload'] as JsonMap)['parameters'] as JsonMap)['max_sentence_silence'], 600);
        unawaited(c.conn.close());
        live.set.close();
        async.elapse(const Duration(seconds: 5));
        expect(http.closes, 1, reason: "the set closes the client the task recognizer's re-hearing shares");
      });
    });
  }
}
