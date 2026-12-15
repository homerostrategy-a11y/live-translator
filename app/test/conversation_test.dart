import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/turns.dart';
import 'package:live_translator_2/store/export.dart';

import '../tool/compare_lost.dart' show echoDrops, lateEcho;
import 'fakes/harness.dart';

void main() {
  group('A conversation', () {
    test('one-language sentences both ways: each on its side, translated, voiced on its ear', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('Good morning, how are you?', at: 1.0, seconds: 2.0),
          Utterance('我很好，谢谢。', at: 5.0, seconds: 1.5),
        ]);
        h.translator.answers.addAll({'Good morning, how are you?': '早上好，你好吗？', '我很好，谢谢。': 'I am fine, thanks.'});
        h.start();
        h.run(12);
        h.stop();

        final en = h.sentence('Good morning, how are you?');
        final zh = h.sentence('我很好，谢谢。');
        expect([en.lang, en.lang.speaker, en.translation], [Lang.en, 1, '早上好，你好吗？']);
        expect([zh.lang, zh.lang.speaker, zh.translation], [Lang.zh, 2, 'I am fine, thanks.']);
        expect(h.session.book.turns.map((t) => t.lang), [Lang.en, Lang.zh]);
        expect([en.state, zh.state], [SentenceState.played, SentenceState.played]);

        // One translation each, in the right direction; one voice each, in the other language.
        expect(h.translator.requests.map((r) => '${r.from.code}>${r.to.code}'), ['en>zh', 'zh>en']);
        expect(h.voicesIn(Lang.zh), ['早上好，你好吗？']);
        expect(h.voicesIn(Lang.en), ['I am fine, thanks.']);
        // The Chinese voice went to lane 0 (left with the default split), the English to lane 1.
        expect(h.audio.stereoMode, 1);
        expect(h.audio.pushedMs[0], h.voice.lengthMs('早上好，你好吗？'));
        expect(h.audio.pushedMs[1], h.voice.lengthMs('I am fine, thanks.'));

        // The journal has v1's latency names, measured from the end of speech.
        final r = h.record('Good morning, how are you?');
        expect(r['speech_end_mono_ms'], 3000);
        expect(r['heard_final_ms'], 500);
        expect(r['first_text_ms'], 900);
        expect(r['first_audio_mixer_ms'], 1200);
        expect(r['state'], 'played');
        // What was heard is a stretch of the call's one recording (every microphone frame), not
        // a clip of its own.
        expect(h.memory.rows.first['recording'], 'session_test.wav');
        expect(h.memory.recorded, h.session.sampleClock.samples * 2);
        expect([r['start_sample'], r['end_sample']], [16000, 48000]);
        expect(r.containsKey('source_wav'), isFalse);
        expect(r['voice_wav'], 'session_test_audio/s1_voice.wav');
        h.drain();
      });
    });

    test('a short reply right after the other side gets its own card and voice', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('Can you deliver them by Friday?', at: 1.0, seconds: 2.0),
          Utterance('好的。', at: 3.3, seconds: 0.4),
          Utterance('每件四十五元。', at: 5.0, seconds: 1.5),
          // Not "OK.": a bare "OK." that begins within 1 s of the app's own "OK." is taken as its echo.
          Utterance('Deal.', at: 6.7, seconds: 0.3),
        ]);
        h.translator.answers.addAll({'好的。': 'OK.', 'Deal.': '成交。'});
        h.start();
        h.run(14);
        h.stop();

        expect(h.sentences.map((s) => s.heard), ['Can you deliver them by Friday?', '好的。', '每件四十五元。', 'Deal.']);
        expect(h.session.book.turns.map((t) => t.lang), [Lang.en, Lang.zh, Lang.en]);
        expect(h.session.book.turns[1].heard, '好的。每件四十五元。');
        expect(h.sentence('好的。').state, SentenceState.played);
        expect(h.sentence('Deal.').state, SentenceState.played);
        expect(h.voicesIn(Lang.en), contains('OK.'));
        expect(h.voicesIn(Lang.zh), contains('成交。'));
        expect(h.memory.traces('duplicate_final'), isEmpty);
        h.drain();
      });
    });

    test('a mixed sentence gives exactly one card', () {
      fakeAsync((async) {
        // Words are weighed against Han characters; a tie goes to the recognizer's label.
        final h = Harness(async, [
          Utterance('没事没事 no no no okay', at: 1.0, seconds: 2.0, label: 'zh'),
          Utterance('我们用WeChat联系吧。', at: 6.0, seconds: 2.0, label: 'en'),
          Utterance('Please call 王小明 tomorrow morning.', at: 11.0, seconds: 2.0, label: 'zh'),
        ]);
        h.start();
        h.run(18);
        h.stop();

        expect(h.sentences, hasLength(3));
        expect(h.session.book.turns.map((t) => t.sentences.length), [1, 1, 1]);
        expect(h.sentences.map((s) => s.lang), [Lang.zh, Lang.zh, Lang.en]);
        expect(h.records.map((r) => r['decision']), ['label', 'script', 'script']);
        expect(h.translator.requests, hasLength(3));
        expect(h.voice.requests, hasLength(3));
        expect(h.sentences.every((s) => s.state == SentenceState.played), isTrue);
        h.drain();
      });
    });

    test('same side with a gap under 1.5 s joins the card; a longer gap starts a new one', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('First sentence here.', at: 1.0, seconds: 1.5),
          Utterance('Second one follows.', at: 3.0, seconds: 1.5),
          Utterance('After a long pause.', at: 6.5, seconds: 1.5),
        ]);
        h.start();
        h.run(12);
        h.stop();

        final turns = h.session.book.turns;
        expect(turns.map((t) => t.sentences.map((s) => s.id).toList()), [
          ['s1', 's2'],
          ['s3'],
        ]);
        expect(turns.first.heard, 'First sentence here. Second one follows.');
        expect(turns.first.translation, '【中】First sentence here.【中】Second one follows.');
        expect(h.records.map((r) => r['turn_id']), ['t1', 't1', 't2']);
        h.drain();
      });
    });

    // Item 3 of the pipeline review: 1.0 s of recording apart, but the microphone was away for 60 s between them.
    test('the 1.5 s that joins a card is time: a microphone gap counts in it', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('First sentence here.', at: 1.0, seconds: 1.0),
          Utterance('Second one follows.', at: 3.0, seconds: 1.0),
        ]);
        h.start();
        h.run(2.8);
        h.mic.away = true;
        h.run(60);
        h.mic.away = false;
        h.run(0.7); // the second sentence is being said
        expect(h.session.book.partial?.text, isNotNull);
        expect(h.session.book.partialJoinsLast(), isFalse, reason: 'its live text shows as a new card');
        h.run(5);
        h.stop();
        expect(h.records.map((r) => (r['turn_id'], r['speech_end_mono_ms'])), [('t1', 2000), ('t2', 64000)]);
        h.drain();
      });
    });

    test('a sentence outside the pair is heard again with the Mandarin pin', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('สวัสดีครับ', at: 1.0, seconds: 1.0, label: 'th')]);
        h.recognizer.rehearAnswer = '你好。';
        h.start();
        h.run(8);
        h.stop();

        final s = h.sentences.single;
        expect([s.heard, s.lang, s.reheard, s.state], ['你好。', Lang.zh, true, SentenceState.played]);
        expect(h.recognizer.rehears.single.pinned, Lang.zh);
        expect(h.recognizer.rehears.single.pcm.length, 16000 * 2);
        expect(h.record('你好。')['off_pair'], true);
        expect(h.translator.requests.single.from, Lang.zh);
        h.drain();
      });
    });

    // Job C of P1b-2/3: the re-hearing's answer gets the app's own language decision (P1b-1: the pin does not set
    // the script, and the service makes up a sentence for silence). Each branch failed on 6a538b7.
    test('re-heard in English: the sentence is English, on its own card, translated to Mandarin, voiced on that ear',
        () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('สวัสดีครับ', at: 1.0, seconds: 1.0, label: 'th')]);
        h.recognizer.rehearAnswer = 'Are we meeting at the station?';
        h.translator.answers['Are we meeting at the station?'] = '我们在车站见面吗？';
        h.start();
        h.run(8);
        h.stop();

        final s = h.sentences.single;
        expect([s.heard, s.lang, s.reheard, s.state],
            ['Are we meeting at the station?', Lang.en, true, SentenceState.played]);
        expect(h.session.book.turns.map((t) => (t.lang, t.sentences.single.id)), [(Lang.en, s.id)]);
        expect(h.translator.requests.map((r) => '${r.from.code}>${r.to.code}'), ['en>zh']);
        expect([...h.voicesIn(Lang.zh), '|', ...h.voicesIn(Lang.en)], ['我们在车站见面吗？', '|']);
        // Item 7 of the P1b-2/3 fix round: the audio went to the Mandarin ear (lane 0), none to the English one.
        expect([h.audio.pushedMs[0] > 0, h.audio.pushedMs[1]], [true, 0]);
        final r = h.record('Are we meeting at the station?');
        expect([r['lang'], r['speaker'], r['turn_id'], r['decision'], r['reheard'], r['off_pair']],
            ['en', 1, s.turnId, 'script', true, true]);
        h.drain();
      });
    });

    test('re-heard in Mandarin: the sentence stays Mandarin, and its row says the answer decided it', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('สวัสดีครับ', at: 1.0, seconds: 1.0, label: 'th')]);
        h.recognizer.rehearAnswer = '你好。';
        h.start();
        h.run(8);
        h.stop();

        final s = h.sentences.single;
        expect([s.lang, s.state, h.session.book.turns.single.lang], [Lang.zh, SentenceState.played, Lang.zh]);
        expect(h.translator.requests.map((r) => '${r.from.code}>${r.to.code}'), ['zh>en']);
        final r = h.record('你好。');
        expect([r['lang'], r['speaker'], r['turn_id'], r['decision']], ['zh', 2, s.turnId, 'script'],
            reason: 'the sentence row said "script outside the pair"; the decision on the answer replaces it');
        h.drain();
      });
    });

    for (final answer in ['ありがとうございます。', '。']) {
      test('re-heard ${answer.length > 1 ? 'outside the pair' : 'with no speech'}: off_pair, no translation, no voice',
          () {
        fakeAsync((async) {
          final h = Harness(async, [Utterance('สวัสดีครับ', at: 1.0, seconds: 1.0, label: 'th')]);
          h.recognizer.rehearAnswer = answer;
          h.start();
          h.run(8);
          h.stop();

          final r = h.record('สวัสดีครับ');
          expect([r['state'], r['reason'], r['reheard'], r['translated_text']],
              ['not_translated', 'off_pair', null, null]);
          expect(h.recognizer.rehears, hasLength(1), reason: 'an answer is no failure: no second request');
          expect([h.translator.requests.length, h.voice.requests.length], [0, 0]);
          h.drain();
        });
      });
    }

    // Item 5 of the P1b-2/3 fix round: a blank answer is no speech, and is not asked again (the service makes up a
    // sentence for silence, P1b-1).
    for (final blank in ['', ' \n']) {
      test('a blank re-hearing answer (${jsonEncode(blank)}) is no speech: off_pair at once, no second request', () {
        fakeAsync((async) {
          final h = Harness(async, [
            Utterance('안녕하세요', at: 1.0, seconds: 1.0, label: 'ko'),
            Utterance('Then English again.', at: 4.0, seconds: 1.5),
          ]);
          h.recognizer.rehearAnswer = blank;
          h.start();
          h.run(12);
          h.stop();

          expect(h.recognizer.rehears, hasLength(1));
          final t = h.memory.traces('rehear_request').single;
          expect((t['attempts'], t['outcome'], t['ms']), (1, 'ok', 300));
          final r = h.record('안녕하세요');
          expect([r['state'], r['reason']], ['not_translated', 'off_pair']);
          expect(h.translator.requestsFor('안녕하세요'), 0);
          expect(h.sentence('Then English again.').state, SentenceState.played);
          h.drain();
        });
      });
    }

    // Item 34 of the pipeline review: final at 2.5 s; the re-hearing answers only after 12 s.
    test('a re-hearing that does not answer is asked once more at 3 s, and the sentence is not translated at 6 s', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('สวัสดีครับ', at: 1.0, seconds: 1.0, label: 'th')]);
        h.recognizer
          ..rehearAnswer = '你好。'
          ..rehearDelay = const Duration(seconds: 12);
        h.start();
        h.run(5.4);
        expect(h.recognizer.rehears, hasLength(1));
        h.run(0.2);
        expect(h.recognizer.rehears, hasLength(2), reason: 'the retry at 5.5 s');
        h.run(2.8);
        expect(h.sentences.single.state, SentenceState.rehearing, reason: 'at 8.4 s');
        h.run(0.2);
        final r = h.records.single;
        expect((r['state'], r['reason']), ('not_translated', 'off_pair'));
        final t = h.memory.traces('rehear_request').single;
        expect((t['attempts'], t['outcome'], t['ms']), (2, 'timeout', 6000));
        expect(h.translator.requests, isEmpty);
        h.stop();
        h.drain();
      });
    });

    // Item 12 of the pipeline review: the sentence outside the pair is final at 2.5 s and heard again by 4.7 s (a
    // blank answer ends it then); the next one, heard directly, is final at 3.5 s and has its voice from 4.2 s.
    for (final answer in ['开门。', '']) {
      final heard = answer.isEmpty ? ', and leaves it when it cannot be' : '';
      test('a sentence heard again keeps its place on its ear$heard', () {
        fakeAsync((async) {
          final h = Harness(async, [
            Utterance('สวัสดีครับ', at: 1.0, seconds: 1.0, label: 'th'),
            Utterance('请稍等。', at: 2.4, seconds: 0.6),
          ]);
          h.recognizer
            ..rehearAnswer = answer
            ..rehearDelay = const Duration(milliseconds: 2200);
          h.start();
          h.run(15);
          h.stop();
          final firstAudio = [for (final r in h.memory.rows) if (r.containsKey('first_audio_mixer_ms')) r['id']];
          expect(firstAudio, answer.isEmpty ? ['s2'] : ['s1', 's2'], reason: 'the order the two were said in');
          expect(h.sentences.map((s) => s.state),
              [answer.isEmpty ? SentenceState.notTranslated : SentenceState.played, SentenceState.played]);
          h.drain();
        });
      });
    }

    // The place kept while it is heard again goes to the 4 s rule at 4.9 s: the next sentence has 4.2 s of voice
    // and a third one 0.2 s. Heard again at 5.1 s, it is translated and ends text only, and no place is left open.
    test('a sentence heard again whose place the 4 s rule took ends text only and leaves its ear free', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('สวัสดีครับ', at: 1.0, seconds: 1.0, label: 'th'),
          Utterance('请稍等。', at: 2.4, seconds: 0.6),
          Utterance('好的。', at: 3.2, seconds: 0.5),
        ]);
        h.recognizer
          ..rehearAnswer = '开门。'
          ..rehearDelay = const Duration(milliseconds: 2600);
        h.voice.fixedMs
          ..[FakeTranslator.marked('请稍等。', Lang.en)] = 4200
          ..[FakeTranslator.marked('好的。', Lang.en)] = 200;
        h.start();
        h.run(10);
        expect(h.session.playback.length(Lang.en), 0, reason: 'no place is left on the English ear');
        final r = h.record('开门。');
        expect((r['state'], r['reason'], r['translated_text']),
            ('text_only', 'backlog', FakeTranslator.marked('开门。', Lang.en)));
        expect(h.voice.requestsFor(FakeTranslator.marked('开门。', Lang.en)), 0);
        h.stop();
        h.drain();
      });
    });

    // P1b-2/3 fix round 1, item 1: the app's own voice heard back, written by the live recognizer outside the pair
    // ("Okay" labelled fr; the Mandarin voice heard as kana), and given back by re-hearing in the voice's language.
    for (final (said, voiced, heardBack, label, answer) in [
      ('好的。', 'Okay.', 'Okay', 'fr', 'Okay'),
      ('See you tomorrow.', '我们明天见。', 'ミンティエンジエン', 'ja', '我们明天见。'),
    ]) {
      test('re-heard as the app\'s own voice ("$answer"): not translated, reason echo, no translation, no voice', () {
        fakeAsync((async) {
          final h = Harness(async, [
            Utterance(said, at: 1.0, seconds: 0.6),
            Utterance(heardBack, at: 3.0, seconds: 0.5, label: label), // while the voice of [said] plays
          ]);
          h.translator.answers[said] = voiced;
          h.recognizer.rehearAnswer = answer;
          h.start();
          h.run(10);
          expect([h.session.playback.length(Lang.zh), h.session.playback.length(Lang.en)], [0, 0],
              reason: 'its place on the English ear is given up before Stop');
          h.stop();

          final r = h.record(heardBack);
          expect([r['state'], r['reason'], r['translated_text']], ['not_translated', 'echo', null]);
          expect(h.recognizer.rehears, hasLength(1));
          expect(h.translator.requests.map((q) => q.text), [said]);
          expect(h.voice.requests.map((v) => v.text), [voiced]);
          h.drain();
        });
      });

      // Codex BROKEN 2 of the diff check of fix round 1: the echo found on re-hearing leaves the `ignored` row that
      // the session's own check leaves for the same words heard in the voice's language at the same place, so the
      // late-echo check by ear (`tool/compare_lost.dart`) lists it as it lists the session's. The voice of [said]
      // plays from 2.8 s to 3.4 s: heard back at 3.0 s it began while the voice sounded; at 3.9 s, 0.5 s after the
      // voice's end, it is a late echo, to check by ear.
      for (final (at, late) in [(3.0, false), (3.9, true)]) {
        test("re-heard as the app's own voice (\"$answer\") at $at s: the same ignored echo row as the session's own "
            "check${late ? ', a late echo' : ''}", () {
          Map<String, Object?> echoRow(String heard, String recognizerLabel) {
            late Map<String, Object?> row;
            fakeAsync((async) {
              final h = Harness(async, [
                Utterance(said, at: 1.0, seconds: 0.6),
                Utterance(heard, at: at, seconds: 0.5, label: recognizerLabel),
              ]);
              h.translator.answers[said] = voiced;
              h.recognizer.rehearAnswer = answer;
              h.start();
              h.run(10);
              h.stop();
              final drops = echoDrops(h.memory.record);
              expect([drops.length, lateEcho(drops.single)], [1, late]);
              row = Map.of(drops.single)..remove('at_ms');
              h.drain();
            });
            return row;
          }

          final reheard = echoRow(heardBack, label), atFinal = echoRow(answer, said == '好的。' ? 'en' : 'zh');
          expect(reheard, atFinal);
          expect([reheard['heard_text'], reheard['echo_of'], reheard['start_sample'], reheard['end_sample']],
              [answer, 's1', (at * 16000).round(), ((at + 0.5) * 16000).round()]);
          expect([reheard['speech_start_mono_ms'], reheard['voice_end_mono_ms']], [(at * 1000).round(), 3400]);
          expect(reheard.keys.toSet(), {'type', 'event', 'reason', 'heard_text', 'echo_of', 'start_sample',
              'end_sample', 'speech_start_mono_ms', 'voice_end_mono_ms'});
        });
      }
    }

    // Codex BROKEN 3: the app's "Okay" comes back labelled fr after an English sentence and is taken as Mandarin
    // until re-hearing finds it is the voice. The English speaker's "50" after it, with no label and no language of
    // its own, goes to the English side, the side of the sentence before the echo.
    test('an echo found on re-hearing gives the last language back: a later "50" goes to the side before it', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('好的。', at: 1.0, seconds: 0.6),
          Utterance('See you at the station.', at: 2.2, seconds: 1.2),
          Utterance('Okay', at: 4.0, seconds: 0.5, label: 'fr'), // while the voice of 好的。 plays
          Utterance('50', at: 6.5, seconds: 0.5, label: ''),
        ]);
        h.translator.answers['好的。'] = 'Okay.';
        h.voice.fixedMs['Okay.'] = 3000;
        h.recognizer.rehearAnswer = 'Okay';
        h.start();
        h.run(12);
        h.stop();

        expect([h.record('Okay')['reason'], h.record('50')['lang']], ['echo', 'en']);
        expect(h.session.book.turns.map((t) => '${t.lang.code}: ${t.sentences.map((s) => s.heard).join(' | ')}'),
            ['zh: 好的。', 'en: See you at the station.', 'zh: Okay', 'en: 50']);
        h.drain();
      });
    });

    test('a late English re-hearing translates in capture order and leaves the latest language for 50', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('สวัสดีครับ', at: 1.0, seconds: 1.0, label: 'th'),
          Utterance('请稍等。', at: 2.4, seconds: 0.6),
          Utterance('50', at: 6.0, seconds: 0.5, label: ''),
        ]);
        h.recognizer
          ..rehearAnswer = 'Send it today.'
          ..rehearDelay = const Duration(milliseconds: 2200);
        h.translator.answers['Send it today.'] = '今天寄出。';
        h.start();
        h.run(4);
        expect(h.sentences.map((s) => s.heard), ['สวัสดีครับ', '请稍等。']);
        h.run(8);
        h.stop();

        final r = h.record('Send it today.');
        expect([r['state'], r['reason'], r['lang'], r['reheard'], r['translated_text']],
            ['played', null, 'en', true, '今天寄出。']);
        final book = h.session.book;
        expect(book.turns.map((t) => (t.lang, t.heard)),
            [(Lang.en, 'Send it today.'), (Lang.zh, '请稍等。'), (Lang.zh, '50')]);
        expect(h.records.map((r) => r['turn_id']), book.turns.map((t) => t.id));
        expect(h.translator.requests.map((q) => q.text), ['请稍等。', 'Send it today.', '50']);
        expect(h.translator.requests[1].context, isEmpty);
        expect(h.voicesIn(Lang.zh), ['今天寄出。']);
        expect(h.record('50')['lang'], 'zh');
        h.drain();
      });
    });

    test('moving the middle of a joined Mandarin card splits and journals its later sentences', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('先说。', at: 1.0, seconds: 0.5),
          Utterance('안녕', at: 2.0, seconds: 0.5, label: 'ko'),
          Utterance('请稍等。', at: 3.0, seconds: 0.5),
          Utterance('好的。', at: 3.8, seconds: 0.5),
        ]);
        h.recognizer
          ..rehearAnswer = 'Wait here.'
          ..rehearDelay = const Duration(milliseconds: 2200);
        h.start();
        h.run(5);
        final book = h.session.book;
        expect(book.turns.single.sentences, hasLength(4));
        h.run(7);
        h.stop();
        expect(book.turns.map((t) => (t.lang, t.heard, t.endSample)), [
          (Lang.zh, '先说。', 24000), (Lang.en, 'Wait here.', 40000), (Lang.zh, '请稍等。好的。', 68800),
        ]);
        expect((book.lastLang, book.totalSentences, book.totalTurns), (Lang.zh, 4, 3));
        expect(h.sentences.map((s) => s.id), ['s1', 's2', 's3', 's4']);
        expect(h.sentence('Wait here.').translation, '【中】Wait here.');
        expect(h.translator.requests.singleWhere((r) => r.reheard).context.single.heard, '先说。');
        expect(h.records.map((r) => r['turn_id']), ['t1', 't2', 't3', 't3']);
        expect(h.memory.record.summary.turns, 3);
        expect(h.memory.rows.last['turns'], 3);
        h.drain();
      });
    });

    test('a re-hearing cannot put a card evicted by maxTurns back into the live book', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('안녕', at: 1.0, seconds: 0.5, label: 'ko'),
          Utterance('Next.', at: 2.0, seconds: 0.5),
        ], maxLiveTurns: 1);
        h.recognizer
          ..rehearAnswer = 'First.'
          ..rehearDelay = const Duration(milliseconds: 2200);
        h.start();
        h.run(8);
        h.stop();
        expect(h.session.book.turns.single.heard, 'Next.');
        expect(h.session.book.totalTurns, 2);
        expect(h.record('안녕')['reheard_text'], 'First.');
        expect(h.translator.requests.map((q) => q.text), ['Next.']);
        h.drain();
      });
    });

    // Item 3: the card left empty by the move is not counted.
    test('re-heard in English alone on its card: session_end counts one card, as History does', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('สวัสดีครับ', at: 1.0, seconds: 1.0, label: 'th')]);
        h.recognizer.rehearAnswer = 'Are we meeting at the station?';
        h.start();
        h.run(8);
        h.stop();

        final end = h.memory.rows.last;
        expect([end['type'], end['sentences'], end['turns']], ['session_end', 1, 1]);
        expect([h.memory.record.summary.turns, h.session.book.turns.length], [1, 1]);
        h.drain();
      });
    });

    // Codex BROKEN 5 of the diff check of fix round 1: the card the move leaves empty is not counted when the moved
    // sentence joins the English card just before it either (0.4 s later, under the 1.5 s join gap): one card.
    test('re-heard in English, joining the English card just before it: session_end, History and export count one', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('Are we meeting at the station?', at: 1.0, seconds: 2.0),
          Utterance('สวัสดีครับ', at: 3.4, seconds: 1.0, label: 'th'),
        ]);
        h.recognizer.rehearAnswer = 'Send it today.';
        h.start();
        h.run(10);
        h.stop();

        expect(h.session.book.turns.map((t) => '${t.lang.code}: ${t.sentences.map((s) => s.heard).join(' | ')}'),
            ['en: Are we meeting at the station? | Send it today.']);
        final end = h.memory.rows.last;
        expect([end['type'], end['sentences'], end['turns']], ['session_end', 2, 1]);
        expect(h.memory.record.summary.turns, 1);
        expect(renderMarkdown(h.memory.record), contains('- Sentences: 2 in 1 cards'));
        h.drain();
      });
    });

    // Item 4: the 4 s rule took its place on the English ear while it was heard again. The drop is put in by hand:
    // a sentence that is still the last has no newer place on that ear that could make the rule take it.
    test('re-heard in English after the 4 s rule took its English place: voiced on the Mandarin ear', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('สวัสดีครับ', at: 1.0, seconds: 1.0, label: 'th')]);
        h.recognizer
          ..rehearAnswer = 'Are we meeting at the station?'
          ..rehearDelay = const Duration(milliseconds: 1000);
        h.start();
        h.run(3);
        final s = h.sentences.single;
        expect(s.state, SentenceState.rehearing);
        h.session.playback.cancel(s.id); // what PlaybackQueue's drop and Session._onDropped do for `backlog`
        h.session.finish(s, SentenceState.textOnly, 'backlog');
        expect(s.voiceEnded, isNotNull);
        h.run(6);
        h.stop();

        expect([s.lang, s.state, s.reason], [Lang.en, SentenceState.played, null]);
        expect(h.voicesIn(Lang.zh), ['【中】Are we meeting at the station?']);
        expect(h.audio.pushedMs[0], greaterThan(0));
        h.drain();
      });
    });

    // Item 8: the move takes the sentence off its card, not the card.
    test('re-heard in English on a card that holds an earlier Mandarin sentence: that card keeps it', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('请稍等。', at: 1.0, seconds: 0.6),
          Utterance('สวัสดีครับ', at: 2.2, seconds: 1.0, label: 'th'), // 0.6 s later: it joins the card
        ]);
        h.recognizer.rehearAnswer = 'Are we meeting at the station?';
        h.start();
        h.run(10);
        h.stop();

        expect(h.session.book.turns.map((t) => '${t.lang.code}: ${t.sentences.map((s) => s.heard).join(' | ')}'),
            ['zh: 请稍等。', 'en: Are we meeting at the station?']);
        expect(h.records.map((r) => (r['turn_id'], r['state'])), [('t1', 'played'), ('t2', 'played')]);
        expect([h.memory.rows.last['turns'], h.memory.record.summary.turns], [2, 2]);
        h.drain();
      });
    });

    // The coordinator's decision (b): the voice is metered as the service bills it (P1b-3: 13 Han characters and
    // "？" were billed 27).
    test('the voice meter counts a Han character as 2 and anything else as 1', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('Are we meeting at the station tomorrow afternoon?', at: 1.0, seconds: 2.0),
          Utterance('好的。', at: 5.0, seconds: 0.6),
        ]);
        h.translator.answers
          ..['Are we meeting at the station tomorrow afternoon?'] = '我们明天下午在火车站见面吗？'
          ..['好的。'] = 'Okay, see you then.';
        h.start();
        h.run(10);
        h.stop();

        expect([for (final r in h.records) (r['usage'] as Map<String, Object?>)['tts_chars']], [27, 19]);
        expect((h.memory.rows.last['usage'] as Map<String, Object?>)['tts_chars'], 46);
        h.drain();
      });
    });

    // Codex (b) of the diff check of fix round 1: 𠮷 (U+20BB7, Extension B) is a Han character: 7 of them and "。".
    test('the voice meter counts a Han character outside the main block and Extension A as 2 as well', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('Please call Mr Wang.', at: 1.0, seconds: 1.5)]);
        h.translator.answers['Please call Mr Wang.'] = '请打给王𠮷先生。';
        h.start();
        h.run(8);
        h.stop();

        expect([for (final r in h.records) (r['usage'] as Map<String, Object?>)['tts_chars']], [15]);
        h.drain();
      });
    });

    test('the translator gets the last 6 cards before the sentence and the glossary', () {
      fakeAsync((async) {
        final script = [
          for (var i = 0; i < 8; i++)
            i.isEven
                ? Utterance('English line $i.', at: 1.0 + i * 3, seconds: 1.0)
                : Utterance('中文第$i句。', at: 1.0 + i * 3, seconds: 1.0),
        ];
        final h = Harness(async, script, glossary: const {'invoice': '发票'});
        h.start();
        h.run(30);
        h.stop();

        final last = h.translator.requests.last;
        expect(last.text, '中文第7句。');
        expect(last.context, hasLength(6));
        expect(last.context.first.heard, '中文第1句。');
        expect(last.context.last.heard, 'English line 6.');
        expect(last.context.last.translated, '【中】English line 6.');
        expect(last.glossary, {'invoice': '发票'});
        h.drain();
      });
    });

    test('silence and noise tags make no card', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('[noise]', at: 1.0, seconds: 1.0),
          Utterance('Real words now.', at: 3.0, seconds: 1.0),
        ]);
        h.start();
        h.run(8);
        h.stop();

        expect(h.sentences.map((s) => s.heard), ['Real words now.']);
        expect(h.memory.traces('ignored').single['heard_text'], '[noise]');
        h.drain();
      });
    });

    // Item 31 of the pipeline review.
    test('a stretch the recognizer failed on makes no card, and its row says where it lies and why', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('Lost words.', at: 1.0, seconds: 1.0),
          Utterance('Real words now.', at: 3.0, seconds: 1.0),
        ]);
        h.recognizer.failing.add('Lost words.');
        h.start();
        h.run(8);
        h.stop();
        expect(h.sentences.map((s) => s.heard), ['Real words now.']);
        final row = h.memory.traces('ignored').single;
        expect([row['reason'], row['error'], row['start_sample'], row['end_sample'], row.containsKey('heard_text')],
            ['recognizer_failed', 'failed (fake)', 16000, 32000, false]);
        h.drain();
      });
    });
  });
}
