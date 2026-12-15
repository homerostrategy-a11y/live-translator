import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import '../tool/chain/qwen_asr_realtime.dart';

import 'fakes/fake_wire.dart';

const String key = 'k3y-fake-0123456789abcdef';
const AlibabaEndpoint endpoint = AlibabaEndpoint(key);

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
  group('qwen3-asr-flash-realtime', () {
    // Real (7 Dec 2026, run q5 of P1b-1's rest): turn 1 (en), 2 s, turn 2 (zh) on one connection, 1 s of lead; ids
    // replaced. The live text comes whole in `stash` (`text` is empty), and some of it after `speech_stopped`.
    final lines = fixtureLines('qwen_asr_realtime.jsonl');
    Map<String, Object?> first(String type) => lines.firstWhere((e) => e['type'] == type);

    FakeSockets server() => FakeSockets()
      ..onOpen = (s) {
        s.serve(lines[0]); // session.created
        s.onJson = (s, m) {
          if (m['type'] == 'session.update') s.serve(lines[1]);
          if (m['type'] == 'session.finish') {
            s.serve(lines.last);
            s.drop(code: 1000);
          }
        };
      };

    test('settings, live text and finals on the session sample clock', () {
      fakeAsync((async) {
        final sockets = server();
        final rec = QwenAsrRealtime(endpoint, rehearer: _NoRehear(), open: sockets.open);
        final c = connect(async, rec, 32000);
        final s = sockets.last;
        expect(s.url.toString(), 'wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3-asr-flash-realtime');
        expect(s.headers['Authorization'], 'Bearer $key');
        expect(s.headers['OpenAI-Beta'], 'realtime=v1');
        final session = s.sent('session.update').single['session'] as Map<String, Object?>;
        expect(session['turn_detection'], {'type': 'server_vad', 'silence_duration_ms': 400});
        expect(session['input_audio_format'], 'pcm');
        expect(session['sample_rate'], 16000);
        expect(session['modalities'], ['text']);
        expect(session.containsKey('input_audio_transcription'), isFalse, reason: 'both languages: no pin');

        for (final f in frames(32000, 100)) {
          c.conn.send(f);
        }
        expect(s.sent('input_audio_buffer.append'), hasLength(100));
        expect(s.audioBytes, 100 * 3200);
        for (final e in lines.skip(2).take(lines.length - 3)) {
          s.serve(e);
        }
        async.flushMicrotasks();

        final partials = c.events.whereType<PartialText>().toList();
        expect(partials.map((p) => p.text), [
          'Are',
          'Are we meeting at the',
          'Are we meeting at the station',
          'Are we meeting at the station tomorrow afternoon?',
          '我们',
          '我们明天下午',
          '我们明天下午在车站见面。',
        ]);
        expect(partials.map((p) => (p.startSample, p.label)),
            [...List.filled(4, (32000 + 856 * 16, 'en')), ...List.filled(3, (32000 + 5336 * 16, 'zh'))]);
        final finals = c.events.whereType<FinalSentence>().toList();
        expect(finals.map((f) => f.text), ['Are we meeting at the station tomorrow afternoon?', '我们明天下午在车站见面。']);
        expect(finals.map((f) => (f.startSample, f.endSample, f.label)),
            [(32000 + 856 * 16, 32000 + 3552 * 16, 'en'), (32000 + 5336 * 16, 32000 + 9056 * 16, 'zh')]);
        expect(finals.every((f) => f.usage == null && f.failure == null), isTrue, reason: 'billed by audio time');

        var closed = false;
        unawaited(c.conn.close().then((_) => closed = true));
        async.flushMicrotasks();
        expect(s.sent('session.finish'), hasLength(1));
        expect(closed, isTrue);
        expect(c.events.whereType<ConnectionClosed>(), isEmpty, reason: 'a close asked for is not a failure');
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('the end-of-sentence wait is 400 ms by default and kept within 200 to 6000 ms', () {
      expect(QwenAsrRealtime(endpoint, rehearer: _NoRehear()).silenceMs, 400);
      expect(QwenAsrRealtime(endpoint, rehearer: _NoRehear(), silenceMs: 50).silenceMs, 200);
      expect(QwenAsrRealtime(endpoint, rehearer: _NoRehear(), silenceMs: 9000).silenceMs, 6000);
      expect(QwenAsrRealtime(endpoint, rehearer: _NoRehear(), silenceMs: 700).setup,
          {'recognizer_end_of_sentence_ms': 700});
    });

    test('the settings go after 1.5 s if session.created never comes', () {
      fakeAsync((async) {
        final sockets = FakeSockets()
          ..onOpen = (s) => s.onJson = (s, m) {
                if (m['type'] == 'session.update') s.serve(lines[1]);
              };
        final rec = QwenAsrRealtime(endpoint, rehearer: _NoRehear(), open: sockets.open);
        RecognizerConnection? conn;
        unawaited(rec.connect(firstSample: 0).then((c) => conn = c));
        async.elapse(const Duration(milliseconds: 1400));
        expect(sockets.last.sent('session.update'), isEmpty);
        async.elapse(const Duration(milliseconds: 200));
        expect(sockets.last.sent('session.update'), hasLength(1));
        expect(conn, isNotNull);
      });
    });

    test('a commit by hand adds silence, never input_audio_buffer.commit, and later times move back', () {
      fakeAsync((async) {
        final sockets = server();
        final c = connect(async, QwenAsrRealtime(endpoint, rehearer: _NoRehear(), open: sockets.open), 0);
        final s = sockets.last;
        for (final f in frames(0, 20)) {
          c.conn.send(f);
        }
        c.conn.commit(); // 2.0 s of speech so far: 600 ms of silence go in (400 ms wait + 200 ms)
        for (final f in frames(32000, 10)) {
          c.conn.send(f);
        }
        expect(s.sent('input_audio_buffer.commit'), isEmpty);
        expect(s.audioBytes, (20 + 6 + 10) * 3200);
        final (started, stopped, completed) = (first('input_audio_buffer.speech_started'),
            first('input_audio_buffer.speech_stopped'), first('conversation.item.input_audio_transcription.completed'));
        s.serve({...started, 'audio_start_ms': 1500, 'item_id': 'a'});
        s.serve({...stopped, 'audio_end_ms': 2300, 'item_id': 'a'}); // inside the added silence
        s.serve({...completed, 'item_id': 'a', 'transcript': 'Long sentence one'});
        s.serve({...started, 'audio_start_ms': 2700, 'item_id': 'b'});
        s.serve({...stopped, 'audio_end_ms': 3500, 'item_id': 'b'});
        s.serve({...completed, 'item_id': 'b', 'transcript': 'and its end.'});
        async.flushMicrotasks();
        final finals = c.events.whereType<FinalSentence>().toList();
        expect(finals.map((f) => (f.startSample, f.endSample)), [(24000, 32000), (33600, 46400)]);
      });
    });

    test('audio that begins later than the connection was opened for keeps its place', () {
      fakeAsync((async) {
        final sockets = server();
        // Opened for sample 32000; when it was ready, the oldest audio still kept began at 48000.
        final c = connect(async, QwenAsrRealtime(endpoint, rehearer: _NoRehear(), open: sockets.open), 32000);
        for (final f in frames(48000, 100)) {
          c.conn.send(f);
        }
        for (final e in lines.skip(2).take(lines.length - 3)) {
          sockets.last.serve(e);
        }
        async.flushMicrotasks();
        expect(c.events.whereType<PartialText>().map((p) => p.startSample),
            [...List.filled(4, 48000 + 856 * 16), ...List.filled(3, 48000 + 5336 * 16)]);
        final finals = c.events.whereType<FinalSentence>().toList();
        expect(finals.map((f) => (f.startSample, f.endSample)),
            [(48000 + 856 * 16, 48000 + 3552 * 16), (48000 + 5336 * 16, 48000 + 9056 * 16)]);
      });
    });

    test('a failed transcription covers its audio and says why, without the key', () {
      fakeAsync((async) {
        final sockets = server();
        final c = connect(async, QwenAsrRealtime(endpoint, rehearer: _NoRehear(), open: sockets.open), 0);
        for (final f in frames(0, 100)) {
          c.conn.send(f);
        }
        for (final e in fixtureLines('qwen_asr_realtime_failed.jsonl')) {
          sockets.last.serve(e);
        }
        async.flushMicrotasks();
        final f = c.events.whereType<FinalSentence>().single;
        expect((f.text, f.startSample, f.endSample), ('', 7000 * 16, 9000 * 16));
        expect(f.failure, contains('InternalError'));
        expect(f.failure, isNot(contains(key)));
        expect(c.events.whereType<ConnectionClosed>(), isEmpty);
      });
    });

    test('an error before the session is ready fails the connect; the key never shows', () {
      fakeAsync((async) {
        final sockets = FakeSockets()..onOpen = (s) => s.serve(fixtureLines('qwen_asr_realtime_error.jsonl').single);
        final error = connectError(async, QwenAsrRealtime(endpoint, rehearer: _NoRehear(), open: sockets.open));
        expect(error, isA<Refusal>(), reason: 'a refused key is final (P1b-1 fix round)');
        expect('$error', contains('invalid_api_key'));
        expect('$error', isNot(contains(key)));
        expect(sockets.last.closed, isTrue);

        final refused = FakeSockets()
          ..failNext = 1
          ..failText = 'refused for $key';
        final e2 = connectError(async, QwenAsrRealtime(endpoint, rehearer: _NoRehear(), open: refused.open));
        expect('$e2', allOf(contains('refused'), isNot(contains(key))));

        final silent = FakeSockets();
        final e3 = connectError(async, QwenAsrRealtime(endpoint, rehearer: _NoRehear(), open: silent.open),
            wait: const Duration(seconds: 11));
        expect('$e3', contains('no answer'));
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('a refusal that comes bare, with no type, fails the connect at once with its own text', () {
      // Real (7 Dec 2026): after session.created the service sent this and dropped the line 3 s later (1006).
      fakeAsync((async) {
        final refused = fixtureLines('qwen_asr_realtime_refused.jsonl');
        final sockets = FakeSockets()..onOpen = (s) => refused.forEach(s.serve);
        final error = connectError(async, QwenAsrRealtime(endpoint, rehearer: _NoRehear(), open: sockets.open));
        expect('$error', allOf(contains('Arrearage'), contains('Access denied')));
        expect(sockets.last.closedByClient, isTrue);
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('the server closing or an error event ends the connection, so the session reconnects', () {
      fakeAsync((async) {
        final sockets = server();
        final rec = QwenAsrRealtime(endpoint, rehearer: _NoRehear(), open: sockets.open);
        final c1 = connect(async, rec, 0);
        sockets.last.drop(code: 1011, reason: 'internal error');
        async.flushMicrotasks();
        expect((c1.events.single as ConnectionClosed).reason, 'closed by the server: 1011 internal error');

        // A code that is not a refusal of the account or its key (invalid_api_key, the fixture's own, is: below).
        final c2 = connect(async, rec, 0);
        final error = fixtureLines('qwen_asr_realtime_error.jsonl').single;
        sockets.last.serve(jsonEncode(error).replaceAll('invalid_api_key', 'Throttling'));
        async.flushMicrotasks();
        final closed = c2.events.single as ConnectionClosed;
        expect(closed.reason, allOf(contains('Throttling'), isNot(contains(key))));
        expect(closed.refusal, isNull);
        expect(sockets.last.closedByClient, isTrue);
      });
    });

    test('an error event with a listed code after session.updated closes the open connection with its refusal', () {
      fakeAsync((async) {
        final sockets = server();
        final c = connect(async, QwenAsrRealtime(endpoint, rehearer: _NoRehear(), open: sockets.open), 0);
        sockets.last.serve(fixtureLines('qwen_asr_realtime_error.jsonl').single);
        async.flushMicrotasks();
        final closed = c.events.single as ConnectionClosed;
        expect(closed.refusal, isA<Refusal>());
        expect('${closed.refusal}', 'invalid_api_key: Invalid API key: [REDACTED]');
        expect(sockets.last.closedByClient, isTrue);
      });
    });

    test('a finish answered with an error, or that cannot be sent, closes at once and is no lost connection', () {
      fakeAsync((async) {
        final sockets = server();
        final rec = QwenAsrRealtime(endpoint, rehearer: _NoRehear(), open: sockets.open);
        final error = fixtureLines('qwen_asr_realtime_error.jsonl').single;
        for (final answer in [(FakeSocket s) => s.serve(error), (FakeSocket s) => throw StateError('gone (fake)')]) {
          final c = connect(async, rec, 0);
          sockets.last.onJson = (s, m) {
            if (m['type'] == 'session.finish') answer(s); // and the socket stays open
          };
          var closed = false;
          unawaited(c.conn.close().then((_) => closed = true));
          async.flushMicrotasks();
          expect([closed, sockets.last.closedByClient], [true, true], reason: 'Stop does not wait 2 s');
          expect(c.events.whereType<ConnectionClosed>(), isEmpty, reason: 'a close asked for is not a failure');
          expect(async.pendingTimers, isEmpty);
        }
      });
    });

    test('re-hearing goes to the pinned recognizer', () async {
      final rehear = _NoRehear();
      final rec = QwenAsrRealtime(endpoint, rehearer: rehear);
      expect(await rec.rehear(Uint8List(320), pinned: Lang.zh), '再听一次');
      expect(rehear.pinned, [Lang.zh]);
    });

    test('the workspace host is a setting', () {
      fakeAsync((async) {
        final sockets = server();
        const ws = AlibabaEndpoint(key, workspaceId: 'ws-0001', workspaceHost: true);
        connect(async, QwenAsrRealtime(ws, rehearer: _NoRehear(), open: sockets.open), 0);
        expect(sockets.last.url.host, 'ws-0001.cn-beijing.maas.aliyuncs.com');
        expect(sockets.last.headers['X-DashScope-WorkSpace'], 'ws-0001');
        const classic = AlibabaEndpoint(key, workspaceId: 'ws-0001');
        expect(classic.hostName, 'dashscope.aliyuncs.com');
      });
    });
  });
}
