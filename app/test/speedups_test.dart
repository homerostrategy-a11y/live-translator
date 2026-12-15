import 'dart:convert';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/config/paths.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/translation.dart';
import 'package:live_translator_2/pipeline/turns.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/store/export.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/ui/controller.dart';
import 'package:live_translator_2/ui/history_view.dart';
import 'package:live_translator_2/ui/live_view.dart';

import 'fakes/harness.dart';
import 'fakes/json_map.dart';

const String english = 'Are we meeting at the station tomorrow?';

/// One English sentence from 1.0 s to 3.0 s; its speech ends at 3000 ms.
List<Utterance> oneSentence() => [Utterance(english, at: 1.0, seconds: 2.0)];

class _WarmVoice extends FakeVoice implements WarmStage {
  int warmUps = 0;
  int closes = 0;

  @override
  Future<void> warmUp() async => warmUps++;

  @override
  Future<void> close() async => closes++;
}

class _ColdTranslator extends FakeTranslator implements WarmStage {
  @override
  Future<void> warmUp() async => throw StateError('no line for sk-abcdef1234567890');

  @override
  Future<void> close() async {}
}

void main() {
  group('speedup 2: early translation', () {
    // The live text is whole from 3.0 s (partials every 100 ms); the final comes after 800 ms of
    // silence, at 3.8 s. The live text has held still for 300 ms at 3.3 s.
    Harness early(FakeAsync async, {Speedups speedups = const Speedups()}) =>
        Harness(async, oneSentence(), speedups: speedups, eosMs: 800, partialEveryMs: 100);

    // Item 36 of the pipeline review: the same text, decided as the other language at its final (a label, or a tie
    // that the sentence before decides).
    test('it is used only when the language is the same too', () {
      fakeAsync((async) {
        final runs = <LivePartial>[];
        final traces = <Object?>[];
        final early = EarlyTranslations(const Speedups(), trace: (_, f) => traces.add(f['reason']), start: (live) {
          runs.add(live);
          return TranslationRun(() => Stream.value(const TranslationUpdate('OK。')), const Duration(seconds: 2),
              FakeClock(async));
        });
        for (final (final1, same) in [(Lang.zh, false), (Lang.en, true)]) {
          early.onPartial(const LivePartial('OK', Lang.en, 0));
          async.elapse(const Duration(milliseconds: 400));
          async.flushMicrotasks();
          expect(early.take('OK', final1) != null, same, reason: 'the final decided as ${final1.code}');
        }
        expect(runs, hasLength(2));
        expect(traces, ['final_differs']);
      });
    });

    test('it is used when the final text is the same, and the translation comes sooner', () {
      final firstText = <bool, int>{};
      final firstAudio = <bool, int>{};
      for (final on in [false, true]) {
        fakeAsync((async) {
          final h = early(async, speedups: on ? const Speedups() : Speedups.off);
          h.start();
          h.run(10);
          h.stop();
          final r = h.record(english);
          expect(r['state'], 'played');
          expect(h.translator.requests.map((q) => q.text), [english], reason: 'one request either way');
          expect(r['early_translation'], on ? true : isNull);
          expect(h.memory.traces('translate_request').single['early'], on ? true : isNull);
          firstText[on] = r['first_text_ms'] as int;
          firstAudio[on] = r['first_audio_mixer_ms'] as int;
          h.drain();
        });
      }
      expect(firstText, {false: 1200, true: 800});
      expect(firstAudio[false]! - firstAudio[true]!, 400);
    });

    test('an early translation of other text is dropped unseen; the final text is translated', () {
      fakeAsync((async) {
        final h = early(async);
        const fin = 'Are we meeting at the station tomorrow afternoon?';
        h.recognizer.finalText[english] = fin;
        h.translator.usage = const Usage(inputTokens: 20, outputTokens: 10);
        h.start();
        h.run(10);
        h.stop();
        expect(h.translator.requests.map((q) => q.text), [english, fin]);
        expect(h.memory.traces('early_translation').single, containsPair('reason', 'final_differs'));
        final r = h.record(fin);
        expect(r['translated_text'], FakeTranslator.marked(fin, Lang.zh));
        expect(r['early_translation'], isNull);
        expect(r['first_text_ms'], 1200);
        expect(h.voice.requests.map((v) => v.text), [FakeTranslator.marked(fin, Lang.zh)],
            reason: 'nothing of the early one');
        final usage = r['usage'] as JsonMap;
        expect((usage['mt_requests'], usage['mt_input_tokens'], usage['mt_output_tokens']), (2, 40, 20),
            reason: 'the dropped request is billed to its sentence');
        h.drain();
      });
    });

    test('live text that changes drops the early translation; at most 3 per sentence', () {
      fakeAsync((async) {
        // Partials every 400 ms: each holds still long enough to start one, then changes.
        final h = Harness(async, oneSentence(), speedups: const Speedups(), eosMs: 800, partialEveryMs: 400);
        h.start();
        h.run(10);
        h.stop();
        final dropped = h.memory.traces('early_translation').toList();
        expect(dropped.map((t) => t['reason']), ['text_changed', 'text_changed', 'text_changed']);
        expect(h.translator.requests, hasLength(4));
        expect(h.translator.requests.last.text, english);
        expect(h.record(english)['state'], 'played');
        expect((h.record(english)['usage'] as JsonMap)['mt_requests'], 4);
        h.drain();
      });
    });

    test('a reconnect drops it, and so does an early translation that failed', () {
      fakeAsync((async) {
        final h = early(async);
        h.start();
        h.run(3.5); // the early translation started at 3.3 s
        h.recognizer.current.drop();
        h.run(6.5);
        h.stop();
        expect(h.memory.traces('early_translation').map((t) => t['reason']), ['connection_closed']);
        expect(h.record(english)['state'], 'played');
        h.drain();
      });
      fakeAsync((async) {
        final h = early(async);
        h.translator
          ..delay = const Duration(milliseconds: 100)
          ..failNext = 2; // both tries of the early translation, done by 3.5 s
        h.start();
        h.run(10);
        h.stop();
        expect(h.memory.traces('early_translation').map((t) => t['reason']), ['early_failed']);
        expect(h.translator.requests, hasLength(3));
        expect(h.record(english)['state'], 'played');
        h.drain();
      });
    });
  });

  group('speedup 3: the voice starts on the first clause', () {
    const zhPieces = ['我们明天下午，', '在车站见面吗？'];

    // Item 15 of the pipeline review: a closing quote after the full stop is no clause of its own.
    test('a translation that ends in a closing quote gives the voice one request, quote and all on the card', () {
      for (final speedups in [const Speedups(earlyTranslation: false), Speedups.off]) {
        fakeAsync((async) {
          const zh = '他说：“我们明天下午见面。”';
          final h = Harness(async, oneSentence(), speedups: speedups);
          h.translator.answers[english] = zh;
          h.start();
          h.run(8);
          h.stop();
          final asked = speedups.voiceFromFirstClause ? '他说：“我们明天下午见面。' : zh;
          expect(h.voice.requests.map((r) => r.text), [asked], reason: 'speedup 3: ${speedups.voiceFromFirstClause}');
          expect((h.record(english)['state'], h.record(english)['translated_text']), ('played', zh));
          h.drain();
        });
      }
    });

    // Last corrections, P-B: a rest of full-width digits is a clause; only one with no letter or digit of any script
    // is not.
    test('a translation that ends in an amount of full-width digits gives the voice its amount', () {
      for (final speedups in [const Speedups(earlyTranslation: false), Speedups.off]) {
        fakeAsync((async) {
          const zh = '双方确认金额：５００。';
          final h = Harness(async, oneSentence(), speedups: speedups);
          h.translator.answers[english] = zh;
          h.start();
          h.run(8);
          h.stop();
          final asked = speedups.voiceFromFirstClause ? ['双方确认金额：', '５００。'] : [zh];
          expect(h.voice.requests.map((r) => r.text), asked, reason: 'speedup 3: ${speedups.voiceFromFirstClause}');
          expect((h.record(english)['state'], h.record(english)['translated_text']), ('played', zh));
          h.drain();
        });
      }
    });

    test('each clause is spoken as it comes; the first audio comes sooner', () {
      final firstAudio = <bool, int>{};
      for (final on in [false, true]) {
        fakeAsync((async) {
          final h = Harness(async, oneSentence(),
              speedups: on ? const Speedups(earlyTranslation: false) : Speedups.off);
          h.translator
            ..pieces[english] = zhPieces
            ..pieceGap = const Duration(milliseconds: 300);
          h.start();
          h.run(8);
          h.stop();
          final r = h.record(english);
          expect(r['state'], 'played');
          expect(r['translated_text'], zhPieces.join());
          expect(r['first_text_ms'], 900); // its first clause, at 3.9 s; it is whole at 4.2 s
          expect(h.voicesIn(Lang.zh), on ? zhPieces : [zhPieces.join()]);
          expect(r['voice_ms'], on ? 1200 : 840);
          expect((r['usage'] as JsonMap)['tts_requests'], on ? 2 : 1);
          expect((r['usage'] as JsonMap)['tts_chars'], billedChars(zhPieces.join())); // a Han character billed as 2
          firstAudio[on] = r['first_audio_mixer_ms'] as int;
          h.drain();
        });
      }
      expect(firstAudio, {false: 1500, true: 1200});
    });

    test('a translation that breaks after its first clause keeps that clause, shown and spoken', () {
      fakeAsync((async) {
        final h = Harness(async, oneSentence(), speedups: const Speedups(earlyTranslation: false));
        h.translator
          ..pieces[english] = ['我们明天下午，', '在车站', '见面吗？']
          ..breakAfterPieces[english] = 1;
        h.start();
        h.run(8);
        h.stop();
        final r = h.record(english);
        expect((r['translated_text'], r['translation_broken'], r['state']), ('我们明天下午，', true, 'played'));
        expect(h.voicesIn(Lang.zh), ['我们明天下午，']);
        expect(h.translator.requests, hasLength(1), reason: 'a translation that has given a clause is not asked again');
        h.drain();
      });
    });

    test('a translation cut in mid-sentence is marked cut on the card, in History and in the export', () {
      fakeAsync((async) {
        final h = Harness(async, oneSentence(), speedups: const Speedups(earlyTranslation: false));
        h.translator
          ..pieces[english] = ['我明天不能来，', '但是后', '天可以。']
          ..breakAfterPieces[english] = 2;
        h.start();
        h.run(8);
        h.stop();
        final r = h.record(english);
        expect((r['translated_text'], r['state'], r['translation_broken']), ('我明天不能来，但是后', 'played', true));
        expect(h.voicesIn(Lang.zh), ['我明天不能来，']);
        expect(renderMarkdown(h.memory.record), contains('| played (translation broken) |'));
        h.drain();
      });
    });

    // The cut is its own fact: a voice that then fails, or Stop, gives the final reason and leaves the mark.
    for (final (end, state, reason) in [
      ('its voice fails', SentenceState.textOnly, 'voice_error'),
      ('Stop while it is spoken', SentenceState.textOnly, 'stopped'),
      ('it plays out', SentenceState.played, null),
    ]) {
      testWidgets('a cut translation, then $end: red on the card, in History and in the export', (tester) async {
        late final Harness h;
        fakeAsync((async) {
          h = Harness(async, oneSentence(), speedups: const Speedups(earlyTranslation: false));
          h.translator
            ..pieces[english] = ['我明天不能来，', '但是后', '天可以。']
            ..breakAfterPieces[english] = 2;
          if (state == SentenceState.textOnly && reason == 'voice_error') h.voice.failing.add('我明天不能来，');
          h.start();
          h.run(reason == 'stopped' ? 4.3 : 8);
          h.stop();
          h.drain();
        });
        final s = h.sentence(english), r = h.record(english);
        expect((s.state, s.reason, r['state'], r['reason']), (state, reason, state.code, reason));
        final status = '${state.code.replaceAll('_', ' ')}${reason == null ? '' : ' (${reason.replaceAll('_', ' ')})'}';
        expect(renderMarkdown(h.memory.record), contains('| $status (translation broken) |'));
        await tester.pumpWidget(MaterialApp(home: Scaffold(body: TurnCard(turn: h.session.book.turns.single))));
        expect(tester.widget<Tag>(find.widgetWithText(Tag, 'translation cut')).warning, isTrue, reason: 'the card');

        final dir = Directory.systemTemp.createTempSync('lt2_cut_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final sessions = Directory(joinPath(dir.path, 'sessions'))..createSync();
        File(joinPath(sessions.path, 'session_test.jsonl')).writeAsStringSync(h.memory.rows.map(jsonEncode).join('\n'));
        final controller = AppController(paths: AppPaths.inFolder(dir, sessions), windows: true);
        await tester.pumpWidget(
            MaterialApp(home: CallView(controller: controller, summary: controller.listCalls().single)));
        expect(tester.widget<Tag>(find.widgetWithText(Tag, 'translation cut')).warning, isTrue, reason: 'History');
      });
    }

    test('a voice that fails, breaks or loses its output while the translation still arrives: final after it', () {
      for (final (fault, state, reason) in [
        ('fails', 'text_only', 'voice_error'),
        ('breaks', 'played', null),
        ('loses its output', 'text_only', 'output_lost'),
      ]) {
        fakeAsync((async) {
          final h = Harness(async, oneSentence(), speedups: const Speedups(earlyTranslation: false));
          h.translator
            ..pieces[english] = ['我们明天下午，', '在车站见面吗？']
            ..pieceGap = const Duration(milliseconds: 1500)
            ..usage = const Usage(inputTokens: 11, outputTokens: 22);
          // The final comes at 3.5 s, the first clause at 3.9 s and the second at 5.4 s.
          if (fault == 'fails') h.voice.failing.add('我们明天下午，');
          if (fault == 'breaks') h.voice.breakAfterFirst.add('我们明天下午，');
          h.start();
          h.run(4.3);
          if (fault == 'loses its output') h.audio.stop();
          h.run(0.9);
          expect(h.sentence(english).state.isFinal, isFalse, reason: 'the voice $fault');
          h.run(5);
          h.stop();
          final rows = h.memory.rows.where((r) => r['id'] == 's1').toList();
          expect(rows.indexWhere((r) => r.containsKey('translated_text')),
              lessThan(rows.indexWhere((r) => r['state'] != null)), reason: 'the voice $fault');
          final r = h.record(english);
          expect((r['state'], r['reason'], r['translated_text']), (state, reason, '我们明天下午，在车站见面吗？'));
          expect(((r['usage'] as JsonMap)['mt_input_tokens'], (r['usage'] as JsonMap)['mt_output_tokens']), (11, 22));
          h.drain();
        });
      }
    });

    // At 4.8 s the voice has ended. At 4.25 s the retry or the first chunk's playback is still active.
    // The last clause comes inside Stop's grace, at 5.4 s.
    for (final (fault, stopAt, state, reason) in [
      ('fails', 4.8, 'text_only', 'voice_error'),
      ('breaks', 4.8, 'played', null),
      ('fails', 4.25, 'text_only', 'stopped'),
      ('breaks', 4.25, 'text_only', 'stopped'),
    ]) {
      test('Stop at $stopAt s while a voice $fault records its final state after the text arrives', () {
        fakeAsync((async) {
          final h = Harness(async, oneSentence(), speedups: const Speedups(earlyTranslation: false));
          h.translator
            ..pieces[english] = ['我们明天下午，', '在车站见面吗？']
            ..pieceGap = const Duration(milliseconds: 1500)
            ..usage = const Usage(inputTokens: 11, outputTokens: 22);
          (fault == 'fails' ? h.voice.failing : h.voice.breakAfterFirst).add('我们明天下午，');
          h.mic.stopDelay = const Duration(milliseconds: 800);
          h.start();
          h.run(stopAt);
          h.stop();
          final rows = h.memory.rows.where((r) => r['id'] == 's1').toList();
          expect(rows.indexWhere((r) => r.containsKey('translated_text')),
              lessThan(rows.indexWhere((r) => r['state'] != null)), reason: 'the text comes before the final state');
          final r = h.record(english);
          expect((r['state'], r['reason'], r['translated_text']), (state, reason, '我们明天下午，在车站见面吗？'));
          expect(((r['usage'] as JsonMap)['mt_input_tokens'], (r['usage'] as JsonMap)['mt_output_tokens']), (11, 22));
          expect(rows.where((r) => r['state'] != null), hasLength(1));
          h.drain();
        });
      });
    }

    // Item 14 of the pipeline review: the voice closes one clause of two with no audio and no error.
    for (final (silent, state, reason, broken, asked) in [
      ('我们明天下午，', 'text_only', 'voice_error', null, 2),
      ('在车站见面吗？', 'played', null, true, 1),
    ]) {
      test('a clause the voice closes with no audio is no voice: "$silent" gives $state', () {
        fakeAsync((async) {
          final h = Harness(async, oneSentence(), speedups: const Speedups(earlyTranslation: false));
          h.translator.pieces[english] = ['我们明天下午，', '在车站见面吗？'];
          h.voice.fixedMs[silent] = 0;
          h.start();
          h.run(10);
          h.stop();
          final r = h.record(english);
          expect((r['state'], r['reason'], r['voice_broken']), (state, reason, broken));
          expect(h.voice.requestsFor('我们明天下午，'), asked, reason: 'a retry only before the first audio');
          h.drain();
        });
      });
    }

    // Item 8 of the pipeline review: the first clause at 3.9 s, its voice from 4.2 s (speedup 3), the second clause
    // only at 8.9 s. Stop at 4.3 s cancels the translation after its grace.
    for (final speedups in [const Speedups(earlyTranslation: false), Speedups.off]) {
      final how = speedups.voiceFromFirstClause ? 'shown and spoken' : 'shown';
      test('Stop while a translation streams keeps the clause that was $how: text only, stopped, cut', () {
        fakeAsync((async) {
          final h = Harness(async, oneSentence(), speedups: speedups);
          h.translator
            ..pieces[english] = ['我们明天下午，', '在车站见面吗？']
            ..pieceGap = const Duration(seconds: 5);
          h.start();
          h.run(4.3);
          expect(h.sentence(english).arriving, '我们明天下午，');
          expect(h.voice.requests.length, speedups.voiceFromFirstClause ? 1 : 0);
          h.stop();
          final r = h.record(english);
          expect((r['state'], r['reason'], r['translated_text'], r['translation_broken']),
              ('text_only', 'stopped', '我们明天下午，', true));
          expect(h.sentence(english).translationBroken, isTrue);
          h.drain();
        });
      });
    }

    test('a sentence dropped for the 4 s rule while its clauses arrive asks for no voice before it ends', () {
      fakeAsync((async) {
        // The plain chain: the voice waits for the whole translation. The first sentence's second clause comes at
        // 6.9 s; the second and third sentences have 6 s and 1 s of voice, and the third drops the first two.
        final h = Harness(async, [
          Utterance(english, at: 1.0, seconds: 2.0),
          Utterance('Number two.', at: 3.2, seconds: 0.5),
          Utterance('Number three.', at: 3.9, seconds: 0.5),
        ]);
        h.translator
          ..pieces[english] = ['我们明天下午，', '在车站见面吗？']
          ..pieceGap = const Duration(seconds: 3);
        h.voice.fixedMs
          ..['【中】Number two.'] = 6000
          ..['【中】Number three.'] = 1000;
        h.start();
        h.run(15);
        h.stop();
        final r = h.record(english);
        expect((r['state'], r['reason'], r['translated_text']), ('text_only', 'backlog', '我们明天下午，在车站见面吗？'));
        expect(h.voice.requestsFor('我们明天下午，在车站见面吗？'), 0);
        expect((r['usage'] as JsonMap)['tts_requests'], 0);
        expect(h.record('Number two.')['reason'], 'backlog');
        h.drain();
      });
    });

    test('a translation that stops giving clauses ends at twice its deadline', () {
      fakeAsync((async) {
        final h = Harness(async, oneSentence(), speedups: const Speedups(earlyTranslation: false));
        h.translator
          ..pieces[english] = zhPieces
          ..pieceGap = const Duration(seconds: 6);
        h.start();
        h.run(12);
        h.stop();
        final r = h.record(english);
        expect((r['translated_text'], r['translation_broken'], r['state']), ('我们明天下午，', true, 'played'));
        final t = h.memory.traces('translate_request').single;
        expect((t['outcome'], t['ms']), ('broken', 5000));
        h.drain();
      });
    });
  });

  group('the translation on the card, clause by clause', () {
    const clauses = ['我们明天下午，', '在车站的东门，', '见面可以吗？'];
    String card(Harness h) => h.session.book.turns.isEmpty ? '' : h.session.book.turns.last.translation;

    /// What the card shows as translation at every 50 ms step of the next [seconds], repeats left out.
    List<String> shownFor(Harness h, double seconds) {
      final seen = [card(h)];
      for (var i = 0; i < seconds * 20; i++) {
        h.run(0.05);
        if (card(h) != seen.last) seen.add(card(h));
      }
      return seen;
    }

    List<Map<String, Object?>> textRows(Harness h) => h.memory.rows.where((r) => r['translated_text'] != null).toList();

    test('a slow three-clause translation shows clause 1 before it is whole; first_text_ms is that moment', () {
      for (final speedups in [const Speedups(earlyTranslation: false), Speedups.off]) {
        fakeAsync((async) {
          final h = Harness(async, oneSentence(), speedups: speedups);
          h.translator
            ..pieces[english] = clauses
            ..pieceGap = const Duration(milliseconds: 600);
          h.start();
          h.run(3.85); // the final came at 3.5 s; the clauses come at 3.9, 4.5 and 5.1 s
          expect(card(h), '');
          h.run(0.1);
          expect(card(h), clauses[0]);
          expect(h.sentences.single.translation, isNull, reason: 'not its translation yet');
          expect(h.sentences.single.firstTextMs, 900);
          expect(textRows(h), isEmpty, reason: 'the journal waits for the whole translation');
          h.run(0.6);
          expect(card(h), clauses.take(2).join());
          h.run(0.6);
          expect((card(h), h.sentences.single.translation), (clauses.join(), clauses.join()));
          h.run(5);
          h.stop();
          final r = h.record(english);
          expect((r['translated_text'], r['first_text_ms'], r['state']), (clauses.join(), 900, 'played'));
          expect(textRows(h), hasLength(1), reason: 'one final row');
          h.drain();
        });
      }
    });

    test('an early translation shows nothing until the final text confirms it, and nothing at all if it differs', () {
      const early = ['早的第一句话，', '早的第二句话。'];
      const fin = 'Are we meeting at the station tomorrow afternoon?';
      for (final differs in [true, false]) {
        fakeAsync((async) {
          // The live text is whole at 3.0 s and its early translation starts at 3.3 s; the final
          // comes at 3.8 s, when the early translation has given both clauses (3.4 and 3.5 s).
          final h = Harness(async, oneSentence(), speedups: const Speedups(), eosMs: 800, partialEveryMs: 100);
          h.translator
            ..delay = const Duration(milliseconds: 100)
            ..pieceGap = const Duration(milliseconds: 100)
            ..pieces[english] = early
            ..answers[fin] = '最后的翻译在这里。';
          if (differs) h.recognizer.finalText[english] = fin;
          h.start();
          h.run(3.75);
          expect(h.translator.requests.map((q) => q.text), [english]);
          expect(h.session.book.turns, isEmpty, reason: 'no card before the final');
          final shown = shownFor(h, 3);
          h.stop();
          if (differs) {
            expect(shown, ['', '最后的翻译在这里。'], reason: 'nothing of the early translation was ever shown');
            expect(h.memory.traces('early_translation').single['reason'], 'final_differs');
            expect(h.record(fin)['first_text_ms'], 900);
          } else {
            expect(shown, ['', early.join()], reason: 'whole at the final, which confirmed it');
            expect(h.record(english)['first_text_ms'], 800);
          }
          expect(textRows(h), hasLength(1));
          h.drain();
        });
      }
    });

    test('a retry replaces what was shown and never doubles it', () {
      // With the voice on the first clause, a try that has given a clause is never asked again:
      // the retry comes after a try that showed nothing.
      fakeAsync((async) {
        final h = Harness(async, oneSentence(), speedups: const Speedups(earlyTranslation: false));
        h.translator
          ..pieces[english] = clauses
          ..failNext = 1;
        h.start();
        h.run(3.4);
        final shown = shownFor(h, 4);
        h.stop();
        expect(shown, ['', clauses[0], clauses.take(2).join(), clauses.join()]);
        final r = textRows(h).single;
        expect((r['translated_text'], r['translate_attempts'], r['first_text_ms']), (clauses.join(), 2, 1300));
        h.drain();
      });
      // In the plain chain the first try shows a clause at 3.9 s and breaks at 4.05 s: its clause
      // goes, and the retry's own clauses come from 4.45 s.
      fakeAsync((async) {
        final h = Harness(async, oneSentence());
        h.translator
          ..pieces[english] = clauses
          ..breakNext = 1;
        h.start();
        h.run(3.4);
        final shown = shownFor(h, 4);
        h.stop();
        expect(shown, ['', clauses[0], '', clauses[0], clauses.take(2).join(), clauses.join()]);
        final r = textRows(h).single;
        expect((r['translated_text'], r['translate_attempts'], r['first_text_ms']), (clauses.join(), 2, 1450));
        expect(h.voicesIn(Lang.zh), [clauses.join()], reason: 'spoken once, whole');
        h.drain();
      });
    });

    test('a translation that ends without an answer takes its clauses off the card', () {
      fakeAsync((async) {
        // The plain chain: both tries show a clause and break; the sentence is not translated.
        final h = Harness(async, oneSentence());
        h.translator
          ..pieces[english] = clauses
          ..breakNext = 2;
        h.start();
        h.run(3.4);
        final shown = shownFor(h, 4);
        h.stop();
        expect(shown, ['', clauses[0], '', clauses[0], '']);
        final s = h.sentences.single;
        expect((s.state, s.reason), (SentenceState.notTranslated, 'translator_error'));
        expect((s.translation, s.arriving, s.firstTextMs), (null, null, null));
        expect(textRows(h), isEmpty);
        h.drain();
      });
    });
  });

  group('speedup 4: warm stages', () {
    test('a warm stage is opened at Start and closed at Stop; a failed warm-up is noted without keys', () {
      fakeAsync((async) {
        final voice = _WarmVoice();
        final h = Harness(async, oneSentence(), voice: voice, translator: _ColdTranslator());
        h.start();
        expect((voice.warmUps, voice.closes), (1, 0));
        h.run(10);
        h.stop();
        expect((voice.warmUps, voice.closes), (1, 1));
        expect(h.memory.traces('warm_up').single['error'], allOf(contains('no line'), isNot(contains('sk-abcdef'))));
        expect(h.records.single['state'], 'played');
        h.drain();
      });
    });
  });

  test('usage and cost per sentence and per call', () {
    fakeAsync((async) {
      const prices = StagePrices(
        recognizer: ModelPrice('asr', perAudioSecond: 0.001),
        rehear: ModelPrice('rehear', perAudioSecond: 0.002),
        translator: ModelPrice('mt', perMillionInputTokens: 1000, perMillionOutputTokens: 2000),
        voice: ModelPrice('tts', perTenThousandChars: 10),
      );
      final h = Harness(async, [
        Utterance(english, at: 1.0, seconds: 2.0),
        Utterance('我们明天下午在车站见面。', at: 5.0, seconds: 2.0),
        Utterance('こんにちは。', at: 9.0, seconds: 1.0, label: 'ja'),
      ], prices: prices);
      h.translator.usage = const Usage(inputTokens: 30, outputTokens: 12);
      h.recognizer.rehearAnswer = '你好。';
      h.start();
      h.run(14);
      h.stop();
      final rows = h.records;
      final usages = [for (final r in rows) r['usage'] as JsonMap];
      expect(usages.map((u) => u['asr_audio_ms']), [3000, 4000, 3000], reason: 'the audio since the sentence before');
      expect(usages.map((u) => u['rehear_audio_ms']), [null, null, 1000]);
      expect(usages.map((u) => (u['mt_requests'], u['mt_input_tokens'], u['mt_output_tokens'])),
          [(1, 30, 12), (1, 30, 12), (1, 30, 12)]);
      final chars = [for (final r in rows) billedChars(r['translated_text'] as String)]; // a Han character billed as 2
      expect(usages.map((u) => (u['tts_requests'], u['tts_chars'])), [for (final c in chars) (1, c)]);
      double cost(int asrMs, int rehearMs, int ttsChars) =>
          asrMs / 1000 * 0.001 + rehearMs / 1000 * 0.002 + 30 / 1e6 * 1000 + 12 / 1e6 * 2000 + ttsChars / 1e4 * 10;
      expect(rows[0]['cost_cny'], closeTo(cost(3000, 0, chars[0]), 1e-6));
      expect(rows[2]['cost_cny'], closeTo(cost(3000, 1000, chars[2]), 1e-6));

      final start = h.memory.rows.first;
      expect(start['models'], {'recognizer': 'asr', 'rehear': 'rehear', 'translator': 'mt', 'voice': 'tts'});
      expect(start['speedups'], {'early_translation': false, 'voice_from_first_clause': false});
      final end = h.memory.rows.last;
      final total = end['usage'] as JsonMap;
      final heardMs = h.session.link.sentSamples ~/ 16;
      expect(total['asr_audio_ms'], heardMs, reason: 'all audio sent is billed, silence included');
      expect((total['mt_requests'], total['mt_input_tokens'], total['mt_output_tokens']), (3, 90, 36));
      expect((total['tts_requests'], total['tts_chars']), (3, chars.reduce((a, b) => a + b)));
      expect(total['rehear_audio_ms'], 1000);
      final callCost = heardMs / 1000 * 0.001 + 0.002 + 3 * (30 / 1e6 * 1000 + 12 / 1e6 * 2000)
          + chars.reduce((a, b) => a + b) / 1e4 * 10;
      expect(end['cost_cny'], closeTo(callCost, 1e-6));
      expect(end['cost_cny_per_min'], closeTo(callCost * 60000 / (end['duration_ms'] as int), 1e-6));
      expect(h.sentences.every((s) => s.state == SentenceState.played), isTrue);
      h.drain();
    });
  });
}
