import 'dart:async';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/pipeline/audio_ring.dart';
import 'package:live_translator_2/pipeline/clock.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/recognition.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/translation.dart';
import 'package:live_translator_2/pipeline/turns.dart';

import 'fakes/call_check.dart';
import 'fakes/call_plan.dart';
import 'fakes/hand_calls.dart';
import 'fakes/harness.dart';

/// A connection whose events the test sends by hand; it counts the commits it gets.
class _Line implements RecognizerConnection, Recognizer {
  final StreamController<RecognizerEvent> _events = StreamController<RecognizerEvent>();
  int commits = 0;

  void say(RecognizerEvent e) => _events.add(e);

  @override
  Future<RecognizerConnection> connect({required int firstSample}) async => this;

  @override
  Future<String> rehear(Uint8List pcm16, {required Lang pinned}) async => '';

  @override
  Stream<RecognizerEvent> get events => _events.stream;

  @override
  void send(MicFrame frame) {}

  @override
  void commit() => commits++;

  @override
  Future<void> close() async => _events.close();
}

/// A recognizer link on [line] with its finals and commits, fed 100 ms frames by [frames].
(RecognizerLink, List<String>, void Function(int n)) _link(FakeAsync async, _Line line) {
  final samples = SampleClock(FakeClock(async));
  final finals = <String>[];
  final link = RecognizerLink(line, AudioRing(), samples, const Deadlines(),
      onPartial: (_) {}, onFinal: (f) => finals.add(f.text), onClosed: (_) {}, onOpen: () {}, onRefused: (_) {},
          trace: (_, _) {});
  void frames(int n) {
    for (var i = 0; i < n; i++) {
      link.send(MicFrame(Uint8List(3200), samples.advance(1600)));
    }
  }

  link.start();
  async.flushMicrotasks();
  return (link, finals, frames);
}

void main() {
  group('The recognizer stream', () {
    test('a disconnect mid-sentence reconnects and replays: nothing lost, nothing doubled', () {
      fakeAsync((async) {
        final h = Harness(
          async,
          [
            Utterance('Hello there.', at: 1.0, seconds: 1.0),
            Utterance('This sentence is cut by a disconnect.', at: 3.0, seconds: 2.0),
            Utterance('And this one comes after.', at: 6.0, seconds: 1.5),
          ],
          checkAudio: true,
        );
        h.start();
        h.run(4.0);
        final first = h.recognizer.current;
        expect(first.emitted.whereType<PartialText>().last.text, startsWith('This sentence'));
        first.drop(); // the server goes away while the second sentence is being spoken
        h.run(8.0);
        h.stop();

        expect(h.recognizer.connections, hasLength(2));
        final second = h.recognizer.connections[1];
        // The new connection starts at the sentence that was in progress (rule 6) and gets every
        // sample from there, in order and as captured.
        expect(second.firstSample, 3 * 16000);
        expect([second.heardFrom, second.gaps, second.overlaps, second.wrongSamples], [3 * 16000, 0, 0, 0]);
        expect(first.wrongSamples, 0);
        final opened = h.memory.traces('connection').where((t) => t['state'] == 'open').toList();
        expect(opened.map((t) => (t['first_sample'], t['replay_ms'])), [(0, 0), (3 * 16000, 1000)]);
        final closed = h.memory.traces('connection').singleWhere((t) => t['state'] == 'closed');
        expect([closed['reason'], closed['unconfirmed_ms']], ['closed', 2000]);
        expect(h.session.reconnects, 1);

        expect(h.sentences.map((s) => s.heard),
            ['Hello there.', 'This sentence is cut by a disconnect.', 'And this one comes after.']);
        expect(h.translator.requests, hasLength(3));
        expect(h.sentences.every((s) => s.state == SentenceState.played), isTrue);
        h.drain();
      });
    });

    test('a final repeated by the new connection is dropped as a duplicate', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('Hello there.', at: 1.0, seconds: 1.0),
          Utterance('Second sentence.', at: 3.0, seconds: 2.0),
        ]);
        h.recognizer.repeatLastFinal = true;
        h.start();
        h.run(4.0);
        h.recognizer.current.drop();
        h.run(6.0);
        h.stop();

        expect(h.recognizer.connections[1].emitted.whereType<FinalSentence>().first.text, 'Hello there.');
        expect(h.memory.traces('duplicate_final').single['end_sample'], 2 * 16000);
        expect(h.sentences.map((s) => s.heard), ['Hello there.', 'Second sentence.']);
        expect(h.translator.requests, hasLength(2));
        h.drain();
      });
    });

    test('with no sentence in progress the replay goes 5 s back, and never into a confirmed sentence', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('Hello there.', at: 1.0, seconds: 1.0),
          Utterance('Said eight seconds later.', at: 10.0, seconds: 1.0),
          Utterance('And the last one.', at: 30.0, seconds: 1.0),
        ], checkAudio: true);
        h.start();
        h.run(4.0);
        h.recognizer.current.drop(); // 2 s after the first sentence ended: 5 s back would be inside it
        h.run(16.0);
        h.recognizer.current.drop(); // at 20 s, 9 s after the second ended
        h.run(15.0);
        h.stop();

        final c = h.recognizer.connections;
        expect(c.map((x) => (x.firstSample, x.heardFrom, x.gaps, x.overlaps, x.wrongSamples)),
            [(0, 0, 0, 0, 0), (2 * 16000, 2 * 16000, 0, 0, 0), (15 * 16000, 15 * 16000, 0, 0, 0)]);
        expect(h.sentences.map((s) => s.heard), ['Hello there.', 'Said eight seconds later.', 'And the last one.']);
        expect(h.memory.traces('duplicate_final'), isEmpty);
        h.drain();
      });
    });

    test('a connection that closes before it could report keeps the start of the sentence in progress', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('Hello there.', at: 1.0, seconds: 1.0),
          Utterance('A long turn that the line cuts twice before it is over.', at: 3.0, seconds: 12.0),
        ], checkAudio: true);
        h.start();
        h.run(13.0);
        h.recognizer.closeAtOnce = 1; // the next connection opens and fails at once
        h.recognizer.current.drop(); // ten seconds into the long turn
        h.run(7.0);
        h.stop();

        // The third connection starts at the long turn as well, not 5 s before the second closed.
        expect(h.recognizer.connections.map((c) => c.firstSample), [0, 3 * 16000, 3 * 16000]);
        expect(h.sentences.map((s) => s.heard),
            ['Hello there.', 'A long turn that the line cuts twice before it is over.']);
        expect([h.sentences.last.startSample, h.sentences.last.endSample], [3 * 16000, 15 * 16000]);
        h.drain();
      });
    });

    test('a connection that fails to open is tried again after pauses, and the audio is not lost', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('Spoken before the connection worked.', at: 0.5, seconds: 1.5)],
            checkAudio: true);
        h.recognizer.failConnects = 3;
        h.start();
        h.run(6);
        h.stop();

        // Pauses of 0, 0.5 and 1 s: the fourth try opens at 1.5 s and replays everything.
        expect(h.recognizer.connectCalls, 4);
        expect(h.memory.traces('connection').where((t) => t['state'] == 'failed'), hasLength(3));
        final c = h.recognizer.current;
        expect([c.firstSample, c.heardFrom, c.gaps, c.overlaps, c.wrongSamples], [0, 0, 0, 0, 0]);
        expect(h.memory.traces('connection').singleWhere((t) => t['state'] == 'open')['replay_ms'], 1500);
        expect(h.sentences.single.heard, 'Spoken before the connection worked.');
        expect(h.session.reconnects, 0);
        h.drain();
      });
    });

    test('a server that fails each connection at once gets growing pauses; one that lasted is retried at once', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('After the quiet.', at: 20.0, seconds: 1.5)]);
        h.recognizer.closeAtOnce = 3;
        h.start();
        h.run(10);
        h.recognizer.current.drop(); // the fourth connection, quiet since it opened at 1.5 s
        h.run(14);
        h.stop();
        final opened = [
          for (final t in h.memory.traces('connection'))
            if (t['state'] == 'open') t['at_ms'],
        ];
        expect(opened, [0, 0, 500, 1500, 10000]);
        expect(h.sentences.single.heard, 'After the quiet.');
        h.drain();
      });
    });

    test('a sentence still open after 15 s is committed by hand', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('This is one very long monologue without a single pause.', at: 1.0, seconds: 20.0),
        ]);
        h.start();
        h.run(16);
        h.mic.silenced = true; // A quiet tail must not trigger another commit on Stop.
        h.run(1);

        final commit = h.memory.traces('commit').single;
        expect([commit['reason'], commit['start_sample']], ['cap', 16000]);
        expect(h.recognizer.current.commits, 1);
        final s = h.sentences.single;
        expect(s.endSample, 16 * 16000);
        expect(s.state.isFinal || s.state == SentenceState.speaking, isTrue);
        h.run(10);
        h.stop();
        expect(h.recognizer.current.commits, 1);
        h.drain();
      });
    });

    test('cutting buffered audio clears stale starts so Stop completes at the same instant', () {
      fakeAsync((a) {
        final line = _Line();
        final (link, _, frames) = _link(a, line);
        frames(20);
        line.say(const PartialText('Old', startSample: 0));
        a.flushMicrotasks();
        link.discardBufferedAudio();
        var stopped = false;
        unawaited(link.stop().then((_) => stopped = true));
        a.flushMicrotasks();
        expect((stopped, line.commits), (true, 0));
      });
    });

    // Item 27 of the pipeline review: the second sentence starts on the sample the first one ends on.
    test('a sentence that starts where the last final ends is still in progress: Stop waits for its final', () {
      fakeAsync((async) {
        final line = _Line();
        final (link, finals, frames) = _link(async, line);
        frames(20);
        line
          ..say(const PartialText('We need', startSample: 0))
          ..say(const PartialText('Send the', startSample: 16000))
          ..say(const FinalSentence('We need the price.', startSample: 0, endSample: 16000));
        async.flushMicrotasks();
        var stopped = false;
        unawaited(link.stop().then((_) => stopped = true));
        async.elapse(const Duration(milliseconds: 50));
        expect(stopped, isFalse, reason: 'Stop waits for the sentence in progress');
        line.say(const FinalSentence('Send the invoice.', startSample: 16000, endSample: 30000));
        async.elapse(const Duration(milliseconds: 50));
        expect((stopped, line.commits), (true, 1));
        expect(finals, ['We need the price.', 'Send the invoice.']);
      });
    });

    // Last corrections, P-A: both adapters can give a final whose start and end are the same sample.
    test('a final that starts and ends on one sample ends its own sentence: no commit at the cap, Stop at once', () {
      fakeAsync((async) {
        final line = _Line();
        final (link, finals, frames) = _link(async, line);
        frames(20);
        line
          ..say(const PartialText('Uh', startSample: 16000))
          ..say(const FinalSentence('', startSample: 16000, endSample: 16000));
        async.flushMicrotasks();
        frames(200); // 20 s of silence: past the 15 s cap
        expect(line.commits, 0, reason: 'no sentence is in progress');
        var stopped = false;
        unawaited(link.stop().then((_) => stopped = true));
        async.flushMicrotasks();
        expect((stopped, line.commits), (true, 0), reason: 'Stop does not wait its grace');
        expect(finals, ['']);
      });
    });

    // Item 28 of the pipeline review: two sentences in progress, from 1 s and from 4 s; the 15 s cap commits the newer.
    test('a final for the older sentence in progress keeps the mark of the cap: the newer one is committed once', () {
      fakeAsync((async) {
        final line = _Line();
        final (link, finals, frames) = _link(async, line);
        frames(50);
        line
          ..say(const PartialText('We need', startSample: 16000))
          ..say(const PartialText('Send the invoice', startSample: 64000));
        async.flushMicrotasks();
        frames(141); // to 19.1 s: the newer one has been spoken for 15 s
        expect(line.commits, 1);
        line.say(const FinalSentence('We need the price.', startSample: 16000, endSample: 40000));
        async.flushMicrotasks();
        frames(10);
        expect(line.commits, 1, reason: 'the newer sentence is still in progress');
        line.say(const FinalSentence('Send the invoice.', startSample: 64000, endSample: 305600));
        async.flushMicrotasks();
        frames(10);
        expect(line.commits, 1);
        unawaited(link.stop());
        async.flushMicrotasks();
      });
    });

    test('no watchdog: a long silence on an open connection never reconnects', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('Before the silence.', at: 1.0, seconds: 1.0),
          Utterance('After two minutes of silence.', at: 125.0, seconds: 2.0),
        ]);
        h.start();
        h.run(130);
        h.stop();

        expect(h.recognizer.connectCalls, 1);
        expect(h.session.reconnects, 0);
        expect(h.sentences.map((s) => s.heard), ['Before the silence.', 'After two minutes of silence.']);
        h.drain();
      });
    });
  });

  // Through the real adapters' time-keeping on a fake socket: the service behind it reports times
  // of its own stream, as the real ones do, and knows which samples it was sent.
  group('Positions after a reconnect', () {
    const model = 'qwen3-asr-flash-realtime'; // the task protocol's run: tool_task_calls_test.dart (P1b-5)
    for (final c in reconnectCalls) {
      test('$model: ${c.name}', () => c.run(null));
    }
  });

  // Last corrections, P-E: the line fails after "Send it." is heard again and its early translation has begun, so it
  // is dropped after the last sentence; its text is a sentence's still open then. The call alone holds its request.
  group('An early translation dropped after the last sentence, of the text of a sentence still open', () {
    for (final (name, between) in [('the last sentence', null), ('an earlier one', 'Thank you very much.')]) {
      test('$name: the usage check takes the call as it is', () {
        final plan = CallPlan.scripted()
          ..speedups = const Speedups(voiceFromFirstClause: false)
          ..eosMs = 1200
          ..say(1000, 'Send it.', Lang.en);
        if (between != null) {
          plan
            ..say(3000, between, Lang.en)
            ..voice['Send it.'] = VoiceKind.silentOnce; // "Send it." is still being voiced at the last sentence
        }
        final run = runPlan(plan
          ..say(8000, 'Send it.', Lang.en)
          ..faults.add(const Fault(9500, failConnects: 99))
          ..stopAtMs = 15000);
        final rows = run.room.journal.rows;
        final last = rows.lastIndexWhere((r) => r['type'] == 'sentence');
        expect(rows[last]['heard_text'], between ?? 'Send it.');
        expect(rows.indexWhere((r) => r['id'] == 's1' && r['state'] != null), greaterThan(last), reason: 's1 is open');
        expect(rows.skip(last).where((r) => r['event'] == 'early_translation').map((r) => r['reason']),
            ['connection_closed']);
        expect(run.room.translator.requests.where((q) => q.text == 'Send it.').map((q) => q.atMs).last, 8800);
        expect(run.violations.map((v) => '$v'), isEmpty);
        final usage = rows.last['usage'] as Map<String, Object?>;
        final sentences = run.room.journal.record.sentences;
        expect(usage['mt_requests'],
            sentences.fold<num>(0, (n, s) => n + ((s['usage'] as Map<String, Object?>)['mt_requests'] as int)) + 1);
      });
    }
  });
}
