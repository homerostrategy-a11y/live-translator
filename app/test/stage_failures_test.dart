import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/translation.dart';
import 'package:live_translator_2/pipeline/turns.dart';

import 'fakes/harness.dart';

/// A translator whose answers never give anything and never end; it counts the answers the app let go.
class _SilentTranslator implements Translator {
  int opened = 0, cancelled = 0;

  @override
  Stream<TranslationUpdate> translate(TranslationRequest request) {
    opened++;
    return StreamController<TranslationUpdate>(onCancel: () => cancelled++).stream;
  }
}

void main() {
  group('A slow or failing stage', () {
    test('answers that never come are let go 10 s after the translation gave up, and at Stop', () {
      fakeAsync((async) {
        final t = _SilentTranslator();
        final h = Harness(async, [
          for (final (i, at) in [1.0, 8.0, 15.0].indexed) Utterance('Sentence ${i + 1} is here.', at: at, seconds: 1.0),
        ], translator: t);
        h.start();
        // Finals at 2.5, 9.5 and 16.5 s; each gives up 5 s later and lets its two answers go 10 s after that.
        h.run(24.4);
        expect((t.opened, t.cancelled), (6, 2));
        h.run(0.2);
        expect((t.opened, t.cancelled), (6, 4));
        expect(h.sentences.map((s) => s.reason), everyElement('translator_timeout'));
        h.stop();
        expect((t.opened, t.cancelled), (6, 6));
        h.drain();
      });
    });

    test('a slow translator is asked once more, then the sentence is shown as text only', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('This one is slow.', at: 1.0, seconds: 1.5),
          Utterance('下一句很快。', at: 5.0, seconds: 1.5),
        ]);
        h.translator.slow['This one is slow.'] = const Duration(seconds: 6);
        h.start();
        h.run(8.2);

        // Final at 3.0 s; both tries missed their 2.5 s deadlines by 8.0 s.
        final slow = h.sentence('This one is slow.');
        expect(h.translator.requestsFor('This one is slow.'), 2);
        expect([slow.state, slow.reason], [SentenceState.notTranslated, 'translator_timeout']);
        final traced = h.memory.traces('translate_request').firstWhere((t) => t['id'] == slow.id);
        expect([traced['attempts'], traced['outcome'], traced['ms']], [2, 'timeout', 5000]);

        // The first try answers at 9.0 s: shown, never spoken.
        h.run(4);
        expect([slow.state, slow.reason, slow.translation],
            [SentenceState.textOnly, 'late_translation', '【中】This one is slow.']);
        expect(h.voice.requestsFor('【中】This one is slow.'), 0);

        // The call went on meanwhile.
        expect(h.sentence('下一句很快。').state, SentenceState.played);
        h.stop();
        final r = h.record('This one is slow.');
        expect([r['state'], r['reason'], r['translated_text']],
            ['text_only', 'late_translation', '【中】This one is slow.']);
        h.drain();
      });
    });

    test('a translator that answers within the second deadline is voiced normally', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('Slow but in time.', at: 1.0, seconds: 1.5)]);
        h.translator.slow['Slow but in time.'] = const Duration(seconds: 3);
        h.start();
        h.run(10);
        h.stop();

        // The first try (from 3.0 s) answered at 6.0 s, inside the second try's deadline: it wins.
        final s = h.sentence('Slow but in time.');
        expect(h.translator.requestsFor('Slow but in time.'), 2);
        expect(s.state, SentenceState.played);
        expect(s.firstTextMs, 6000 - 2500);
        h.drain();
      });
    });

    test('a failing translator is asked once more, then the sentence is marked not translated', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('The translator fails here.', at: 1.0, seconds: 1.5),
          Utterance('But this works.', at: 4.0, seconds: 1.5),
        ]);
        h.translator.failing.add('The translator fails here.');
        h.start();
        h.run(10);
        h.stop();

        final r = h.record('The translator fails here.');
        expect([r['state'], r['reason']], ['not_translated', 'translator_error']);
        expect(h.translator.requestsFor('The translator fails here.'), 2);
        expect(h.sentence('But this works.').state, SentenceState.played);
        h.drain();
      });
    });

    test('a failed voice leaves the sentence as text only and the call continues', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('Voice will fail here.', at: 1.0, seconds: 1.5),
          Utterance('然后继续说话。', at: 4.0, seconds: 1.5),
          Utterance('And English again.', at: 7.0, seconds: 1.5),
        ]);
        h.translator.answers['Voice will fail here.'] = '这里声音会失败。';
        h.voice.failing.add('这里声音会失败。');
        h.start();
        h.run(12);
        h.stop();

        final failed = h.sentence('Voice will fail here.');
        expect([failed.state, failed.reason, failed.translation], [SentenceState.textOnly, 'voice_error', '这里声音会失败。']);
        expect(h.voice.requestsFor('这里声音会失败。'), 2);
        final tries = h.memory.traces('voice_request').where((t) => t['id'] == failed.id);
        expect(tries.map((t) => [t['attempt'], t['outcome']]), [
          [1, 'error'],
          [2, 'error'],
        ]);
        expect(h.sentence('然后继续说话。').state, SentenceState.played);
        expect(h.sentence('And English again.').state, SentenceState.played);
        // Nothing of the failed voice reached the left ear; the next Chinese voice did.
        expect(h.audio.pushedMs[0], h.voice.lengthMs('【中】And English again.'));
        h.drain();
      });
    });

    test('a voice with no audio by its deadline is asked once more, then text only', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('Silent voice.', at: 1.0, seconds: 1.0)]);
        h.voice.silent.add('【中】Silent voice.');
        h.start();
        h.run(10);
        h.stop();

        final s = h.sentence('Silent voice.');
        expect([s.state, s.reason], [SentenceState.textOnly, 'voice_timeout']);
        final tries = h.memory.traces('voice_request').toList();
        expect(tries.map((t) => [t['attempt'], t['outcome'], t['ms']]), [
          [1, 'timeout', 2000],
          [2, 'timeout', 2000],
        ]);
        h.drain();
      });
    });

    test('a voice that breaks after its first audio plays what came and is not asked again', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('Broken voice stream.', at: 1.0, seconds: 1.0)]);
        h.voice.breakAfterFirst.add('【中】Broken voice stream.');
        h.start();
        h.run(8);
        h.stop();

        final s = h.sentence('Broken voice stream.');
        expect(s.state, SentenceState.played);
        expect(h.voice.requestsFor('【中】Broken voice stream.'), 1);
        expect(h.record('Broken voice stream.')['voice_broken'], true);
        expect(h.audio.pushedMs[0], 200);
        h.drain();
      });
    });

    test('voice more than 4 s behind drops the oldest sentences of that ear to text only', () {
      fakeAsync((async) {
        // English sentences back to back, each with 3 s of Chinese voice, and one Chinese
        // sentence in the middle for the other ear.
        final h = Harness(async, [
          Utterance('Number one.', at: 1.0, seconds: 0.8),
          Utterance('Number two.', at: 2.0, seconds: 0.8),
          Utterance('第三句。', at: 3.0, seconds: 0.8),
          Utterance('Number four.', at: 4.0, seconds: 0.8),
          Utterance('Number five.', at: 5.0, seconds: 0.8),
          Utterance('Number six.', at: 6.0, seconds: 0.8),
        ]);
        for (final t in ['one', 'two', 'four', 'five', 'six']) {
          h.voice.fixedMs['【中】Number $t.'] = 3000;
        }
        h.start();
        h.run(30);
        h.stop();

        // Two and four were playing when five and six arrived with more than 4 s ahead of them.
        final dropped = h.sentences.where((s) => s.reason == 'backlog').map((s) => s.heard).toList();
        expect(dropped, ['Number two.', 'Number four.']);
        expect(h.sentence('Number one.').state, SentenceState.played);
        expect(h.sentence('Number six.').state, SentenceState.played, reason: 'the newest is never dropped');
        expect(h.sentence('第三句。').state, SentenceState.played);
        // The backlog as it stood before the rule dropped anything: 2 s still to play and 3 s behind it.
        final end = h.memory.rows.last;
        expect([end['max_voice_backlog_ms'], end['voices_dropped_for_backlog']], [5000, 2]);
        expect(h.session.playback.peakWaitMs, 5000);
        for (final s in h.sentences) {
          expect(s.state.isFinal, isTrue);
        }
        // What was dropped never reached the ear in full.
        final voiced = h.sentences.where((s) => s.lang == Lang.en && s.state == SentenceState.played).length;
        expect(h.audio.pushedMs[0], lessThan(5 * 3000));
        expect(h.audio.pushedMs[0], greaterThanOrEqualTo(voiced * 3000));
        h.drain();
      });
    });

    // Item 5 of the pipeline review. Finals at 2.2, 3.3 and 4.2 s; the second has 4.2 s of voice, the third 0.2 s.
    // When the third one's audio comes, 4.2 s wait ahead of it, and the first, still without a translation, is
    // dropped. Its translation then fails (6.2 s), comes late (from 8.2 s, after both tries missed their deadline at
    // 7.2 s) or comes in time: the first try's first clause at 5.5 s, which asks for no voice, and its second at 7 s.
    for (final (translator, state, reason, text) in [
      ('fails', 'not_translated', 'translator_error', false),
      ('answers late', 'text_only', 'late_translation', true),
      ('answers at 5.5 s', 'text_only', 'backlog', true),
    ]) {
      test('a sentence the 4 s rule drops before its translation came, whose translator then $translator: $state', () {
        fakeAsync((async) {
          const first = 'The first order is slow.';
          final h = Harness(async, [
            Utterance(first, at: 1.0, seconds: 0.7),
            Utterance('The second one.', at: 2.2, seconds: 0.6),
            Utterance('The third.', at: 3.2, seconds: 0.5),
          ], speedups: const Speedups(earlyTranslation: false));
          h.translator
            ..pieces[first] = ['第一个订单很慢，', '请再等一下。']
            ..pieceGap = const Duration(milliseconds: 1500);
          h.voice
            ..fixedMs['【中】The second one.'] = 4200
            ..fixedMs['【中】The third.'] = 200;
          if (translator == 'fails') h.translator.failing.add(first);
          h.translator.slow[first] =
              Duration(milliseconds: switch (translator) { 'fails' => 2000, 'answers late' => 6000, _ => 3300 });
          h.start();
          h.run(5);
          final s1 = h.sentence(first);
          expect((s1.state.isFinal, s1.translation), (false, null), reason: 'dropped at 4.9 s, it waits for it');
          h.run(10);
          h.stop();
          final r = h.record(first);
          expect((r['state'], r['reason'], r['translated_text']),
              (state, reason, text ? '第一个订单很慢，请再等一下。' : null));
          final rows = h.memory.rows.where((r) => r['id'] == 's1' && r['state'] != null).toList();
          expect(rows, hasLength(translator == 'answers late' ? 2 : 1), reason: 'one final state, then a late text');
          expect(h.voice.requests.where((v) => v.text.startsWith('第一个')), isEmpty, reason: 'nor is it voiced');
          h.drain();
        });
      });
    }
  });
}
