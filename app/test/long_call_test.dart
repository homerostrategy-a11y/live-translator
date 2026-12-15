import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/translation.dart';
import 'package:live_translator_2/pipeline/turns.dart';

import 'fakes/harness.dart';

/// What must stay flat during a call, read at one moment.
class _Snapshot {
  _Snapshot(Harness h)
      : ringBytes = h.session.ring.bytes,
        turnsInMemory = h.session.book.turns.length,
        sentencesInMemory = h.session.book.sentencesInMemory,
        inFlight = h.session.inFlight,
        queued = h.session.playback.length(Lang.zh) + h.session.playback.length(Lang.en),
        timers = h.async.pendingTimers.length;

  final int ringBytes;
  final int turnsInMemory;
  final int sentencesInMemory;
  final int inFlight;
  final int queued;
  final int timers;
}

void main() {
  // The plain chain, and the same call with every speedup on, a 400 ms end of sentence and the
  // live text every 100 ms.
  for (final on in [false, true]) {
    test('a simulated 60-minute call keeps memory and queues flat${on ? ', speedups on' : ''}', () {
      fakeAsync((async) {
        // A sentence every 5 s, the two sides taking turns, and one disconnect every 10 minutes
        // in the middle of a sentence.
        final script = [
          for (var i = 0; i < 720; i++)
            i.isEven
                ? Utterance('English sentence number $i.', at: 1.0 + i * 5, seconds: 2.0)
                : Utterance('第$i句中文。', at: 1.0 + i * 5, seconds: 2.0),
        ];
        final h = on
            ? Harness(async, script,
                saveSourceAudio: false, speedups: const Speedups(), eosMs: 400, partialEveryMs: 100)
            : Harness(async, script, saveSourceAudio: false);
        h.start();
        final snapshots = <_Snapshot>[];
        for (var minute = 0; minute < 60; minute++) {
          h.run(2); // one second into the sentence spoken at minute:01
          if (minute % 10 == 3) h.recognizer.current.drop();
          h.run(58);
          if (minute % 5 == 4) snapshots.add(_Snapshot(h));
        }
        h.run(10);
        h.stop();

        expect(h.session.book.totalSentences, 720);
        expect(h.session.reconnects, 6);
        expect(h.memory.traces('duplicate_final'), isEmpty);
        final records = h.records;
        expect(records, hasLength(720));
        expect(records.every((r) => r['state'] == 'played'), isTrue, reason: 'nothing lost or dropped');
        expect(records.map((r) => r['heard_text']).toSet(), hasLength(720), reason: 'nothing doubled');

        final first = snapshots.first;
        for (final s in snapshots) {
          expect(s.ringBytes, first.ringBytes);
          expect(s.turnsInMemory, lessThanOrEqualTo(120));
          expect(s.sentencesInMemory, lessThanOrEqualTo(120));
          expect(s.inFlight, lessThanOrEqualTo(3));
          expect(s.queued, lessThanOrEqualTo(2));
          expect(s.timers, lessThanOrEqualTo(8));
        }
        expect(h.session.playback.peakWaitMs, lessThanOrEqualTo(4000));
        // The mixer's lane stats are read sparingly: about ten times a second while voice plays.
        expect(h.audio.statsReads / 3600, lessThan(12));
        expect(h.sentences.last.state, SentenceState.played);
        if (on) {
          final early = records.where((r) => r['early_translation'] == true).length;
          expect(early, greaterThanOrEqualTo(714), reason: 'all but the sentences cut by a disconnect');
          expect(h.translator.requests.length, lessThanOrEqualTo(720 + 6));
        }
        h.drain();
      });
    });
  }
}
