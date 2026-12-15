import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/audio/mixer.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/playback.dart';

import 'fakes/harness.dart';

/// A playback queue over the mixer wrapper and the fake mixer, with its events in order.
class _Rig {
  _Rig(this.async) {
    final clock = FakeClock(async);
    audio = FakeAudio(clock);
    sink = MixerSink(backend: audio)..open();
    queue = PlaybackQueue(
      sink,
      onFirstAudio: (id) => events.add('first $id'),
      onAudio: (id, queuedMs) => until[id] = clock.nowMs + queuedMs,
      onPlayed: (id, voiced) => events.add('${voiced ? 'played' : 'silent'} $id'),
      onDropped: (id, reason) => events.add(reason == 'backlog' ? 'dropped $id' : '$reason $id'),
    );
  }

  final FakeAsync async;
  late final FakeAudio audio;
  late final MixerSink sink;
  late final PlaybackQueue queue;
  final List<String> events = [];

  /// Until when the audio handed over for each sentence sounds, as the queue last said.
  final Map<String, int> until = {};

  void speak(String id, Lang lane, int ms) {
    queue.open(id, lane);
    queue.add(id, voicePcm(ms));
    queue.end(id);
  }
}

void main() {
  group('The playback queue', () {
    test('plays the sentences of one ear in order, one after the other', () {
      fakeAsync((async) {
        final r = _Rig(async);
        r.queue.open('s1', Lang.zh);
        r.queue.open('s2', Lang.zh);
        r.queue.add('s2', voicePcm(500)); // s2's voice comes first but waits for s1
        r.queue.end('s2');
        expect(r.events, isEmpty);
        r.queue.add('s1', voicePcm(1500));
        r.queue.end('s1');
        expect(r.events, ['first s1']);
        expect(r.audio.pushedMs[0], 1500);
        async.elapse(const Duration(milliseconds: 1600));
        expect(r.events, ['first s1', 'played s1', 'first s2']);
        async.elapse(const Duration(seconds: 1));
        expect(r.events.last, 'played s2');
        expect(async.pendingTimers, isEmpty, reason: 'the timer runs only while an ear is busy');
      });
    });

    test('feeds a long sentence about one second ahead of what plays', () {
      fakeAsync((async) {
        final r = _Rig(async);
        r.queue.open('s1', Lang.en);
        for (var i = 0; i < 25; i++) {
          r.queue.add('s1', voicePcm(200));
        }
        r.queue.end('s1');
        expect(r.audio.pushedMs[1], 1000);
        expect(r.queue.unplayedMs(Lang.en), 5000);
        async.elapse(const Duration(seconds: 2));
        expect(r.audio.pushedMs[1], inInclusiveRange(2800, 3200));
        async.elapse(const Duration(seconds: 4));
        expect(r.events, ['first s1', 'played s1']);
      });
    });

    test('says until when the audio it handed over sounds; a stream that ends later changes nothing', () {
      fakeAsync((async) {
        final r = _Rig(async);
        r.queue.open('s1', Lang.zh);
        r.queue.add('s1', voicePcm(600));
        expect(r.until['s1'], 600);
        async.elapse(const Duration(milliseconds: 300));
        r.queue.add('s1', voicePcm(200));
        expect(r.until['s1'], 800, reason: 'more audio moves its end on');
        async.elapse(const Duration(seconds: 9)); // the stream stays open and gives nothing more
        expect(r.events, ['first s1']);
        r.queue.end('s1');
        expect(r.until['s1'], 800, reason: 'its audio ended at 0.8 s, not when its stream did');
        expect(r.events, ['first s1', 'played s1']);
        // A long sentence is handed over a second ahead: its end moves on with every piece.
        r.queue.open('s2', Lang.zh);
        for (var i = 0; i < 15; i++) {
          r.queue.add('s2', voicePcm(200));
        }
        r.queue.end('s2');
        expect(r.until['s2'], 9300 + 1000);
        async.elapse(const Duration(seconds: 4));
        expect(r.until['s2'], 9300 + 3000);
        expect(r.events.last, 'played s2');
      });
    });

    test('the two ears are independent', () {
      fakeAsync((async) {
        final r = _Rig(async);
        r.speak('s1', Lang.zh, 3000);
        r.speak('s2', Lang.en, 500);
        async.elapse(const Duration(milliseconds: 700));
        expect(r.events, ['first s1', 'first s2', 'played s2']);
        async.elapse(const Duration(seconds: 3));
        expect(r.events.last, 'played s1');
      });
    });

    test('more than 4 s of voice ahead of a newer sentence drops the oldest; the newest always stays', () {
      fakeAsync((async) {
        final r = _Rig(async);
        r.speak('s1', Lang.zh, 3000);
        r.speak('s2', Lang.zh, 3000);
        expect(r.events, ['first s1'], reason: '3 s ahead of s2 is within the limit');
        r.speak('s3', Lang.zh, 3000);
        expect(r.events, ['first s1', 'dropped s1', 'first s2']);
        expect(r.audio.clears[0], 1);
        expect([r.queue.peakWaitMs, r.queue.droppedForBacklog], [6000, 1],
            reason: 'the backlog is measured before the rule drops s1: 3 s of s1 and 3 s of s2 ahead of s3');
        async.elapse(const Duration(seconds: 7));
        expect(r.events, ['first s1', 'dropped s1', 'first s2', 'played s2', 'first s3', 'played s3']);
      });
    });

    test('while the output is away nothing is handed over: the sentence sounding ends, the rest wait whole', () {
      fakeAsync((async) {
        final r = _Rig(async);
        r.speak('s1', Lang.zh, 3000);
        async.elapse(const Duration(milliseconds: 500));
        r.audio
          ..stop()
          ..openResult = -3;
        async.elapse(const Duration(milliseconds: 100));
        expect(r.events, ['first s1', 'output_lost s1']);
        r.speak('s2', Lang.zh, 3000);
        r.speak('s3', Lang.zh, 1000);
        r.speak('s4', Lang.zh, 1000);
        async.elapse(const Duration(seconds: 10));
        expect(r.events, ['first s1', 'output_lost s1'], reason: '4 s ahead of s4 is within the limit, however long');
        r.speak('s5', Lang.zh, 500);
        expect(r.events.last, 'dropped s2');
        expect([r.queue.peakWaitMs, r.queue.droppedForBacklog], [5000, 1]);
        expect(r.audio.pushedMs[0], 3000, reason: 'only s1 went to the output that stopped');

        r.audio.openResult = 3;
        expect(r.sink.reopen(), isTrue);
        async.elapse(const Duration(seconds: 3));
        expect(r.events.sublist(3), ['first s3', 'played s3', 'first s4', 'played s4', 'first s5', 'played s5']);
        expect(r.audio.pushedMs[0], 3000 + 2500, reason: 's3, s4 and s5 whole');
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('an output opened again under the sentence that is sounding: it ends there, and the next one sounds', () {
      fakeAsync((async) {
        final r = _Rig(async);
        r.speak('s1', Lang.zh, 3000);
        r.speak('s2', Lang.zh, 800);
        async.elapse(const Duration(milliseconds: 500));
        expect(r.sink.reopen(), isTrue); // as when the system default moves: what the old output held is gone
        async.elapse(const Duration(milliseconds: 100));
        expect(r.events, ['first s1', 'output_lost s1', 'first s2'], reason: '2.5 s of s1 went with the old output');
        async.elapse(const Duration(seconds: 1));
        expect(r.events.last, 'played s2');
        expect(r.audio.pushedMs[0], 3000 + 800);
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('a newer sentence still waiting for its voice drops nothing', () {
      fakeAsync((async) {
        final r = _Rig(async);
        r.speak('s1', Lang.zh, 6000);
        r.queue.open('s2', Lang.zh);
        async.elapse(const Duration(seconds: 1));
        expect(r.events, ['first s1']);
        r.queue.add('s2', voicePcm(1000));
        expect(r.events, ['first s1', 'dropped s1', 'first s2'], reason: '5 s was ahead of s2 when its voice came');
      });
    });

    test('a cancelled sentence leaves its ear at once; one without audio ends silent', () {
      fakeAsync((async) {
        final r = _Rig(async);
        r.speak('s1', Lang.zh, 2000);
        r.queue.open('s2', Lang.zh);
        r.queue.open('s3', Lang.zh);
        r.queue.cancel('s1');
        expect(r.audio.clears[0], 1);
        r.queue.end('s2');
        expect(r.events, ['first s1', 'silent s2']);
        expect(r.queue.clear(), ['s3']);
        expect(async.pendingTimers, isEmpty);
      });
    });
  });
}
