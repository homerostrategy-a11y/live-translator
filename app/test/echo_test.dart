import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/pipeline/clock.dart';
import 'package:live_translator_2/pipeline/echo.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/translation.dart';
import 'package:live_translator_2/pipeline/turns.dart';

import 'fakes/harness.dart';

class _Clock implements Clock {
  @override
  int nowMs = 0;

  @override
  DateTime get wallNow => DateTime(2026, 12, 5);
}

Sentence _sentence(String id, Lang lang) =>
    Sentence(id: id, lang: lang, heard: '', startSample: 0, endSample: 0, speechEndMs: 0);

void main() {
  group('The echo match (Live Translator 1 cases)', () {
    test('the voice heard back, whole or a stretch of it, in either language', () {
      expect(isOwnVoice('as for me i think the price', 'As for me, I think the price is reasonable.', Lang.en), isTrue);
      expect(isOwnVoice('as for me, i think', 'As for me, I think the unit price is reasonable.', Lang.en), isTrue);
      expect(isOwnVoice('Hello hello, how are you', 'Hello, hello. How are you?', Lang.en), isTrue);
      expect(isOwnVoice('I like the colour red', 'I like the color red.', Lang.en), isTrue, reason: 'a respelling');
      expect(isOwnVoice('价格是每件四十八块', '价格是每件四十八块，明天可以发货。', Lang.zh), isTrue);
      expect(isOwnVoice('对我来说我认为', '对我来说，我认为这个单价很合理。', Lang.zh), isTrue);
      expect(isOwnVoice('你好谢谢你今天来见我', '你好，谢谢你今天来见我。', Lang.zh), isTrue);
    });

    test('a person who changes a word, a name, the order, a negation or a question is kept', () {
      expect(isOwnVoice('Alex called Sam today', 'Sam called Alex today.', Lang.en), isFalse);
      expect(isOwnVoice('turn right and then turn left', 'Turn left and then turn right.', Lang.en), isFalse);
      expect(isOwnVoice('I cannot accept this price.', 'I can accept this price.', Lang.en), isFalse);
      expect(isOwnVoice('Fifty yuan per piece.', 'Fifty yuan per box.', Lang.en), isFalse);
      expect(isOwnVoice('We meet in Boston tomorrow', 'We meet in Bolton tomorrow.', Lang.en), isFalse);
      expect(isOwnVoice('我们不能接受这个价格。', '我们可以接受这个价格。', Lang.zh), isFalse);
      expect(isOwnVoice('我们在东门见面', '我们在西门见面。', Lang.zh), isFalse);
      expect(isOwnVoice('你们明天可以发货', '你们明天可以发货吗？', Lang.zh), isFalse, reason: 'an answer to the question');
      expect(isOwnVoice('Good morning', 'Good morning everyone!', Lang.en), isFalse);
      expect(isOwnVoice('你好', '你好，请问需要什么？', Lang.zh), isFalse);
    });

    test('figures: another figure, another order or a figure cut short is never the echo', () {
      expect(isOwnVoice('The price is 40 yuan', 'The price is 50 yuan.', Lang.en), isFalse);
      expect(isOwnVoice('bus 15 then bus 12', 'Bus 12 then bus 15.', Lang.en), isFalse);
      expect(isOwnVoice('The price is 48 yuan', 'The price is 48.5 yuan.', Lang.en), isFalse);
      expect(isOwnVoice('we can pay forty', 'We can pay forty five.', Lang.en), isFalse);
      expect(isOwnVoice('价格是每件四十八', '价格是每件四十八块五毛。', Lang.zh), isFalse);
      expect(isOwnVoice('每件八块五毛', '每件四十八块五毛。', Lang.zh), isFalse);
      expect(isOwnVoice('We ship 1000 boxes on Friday', 'We ship 1,000 boxes on Friday.', Lang.en), isTrue,
          reason: 'the same figure with a thousands comma');
    });

    test('figures in digits or in words are one figure: the same one can be the echo, another one is a person', () {
      expect(isOwnVoice('价格是每件四十八块', '价格是每件48块，明天可以发货。', Lang.zh), isTrue);
      expect(isOwnVoice('价格是每件四十五块', '价格是每件48块，明天可以发货。', Lang.zh), isFalse);
      expect(isOwnVoice('价格是每件四十八块', '价格是每件48.5元。', Lang.zh), isFalse);
      expect(isOwnVoice('四十八块', '价格是每件48块。', Lang.zh), isTrue);
      expect(isOwnVoice('四十五块', '价格是每件48块。', Lang.zh), isFalse);
      expect(isOwnVoice('我们需要48箱', '我们需要四十八箱。', Lang.zh), isTrue);
      expect(isOwnVoice('总价是485万元', '总价是四百八十五万元。', Lang.zh), isTrue);
      expect(isOwnVoice('折扣是百分之三十', '折扣是30%。', Lang.zh), isTrue);
      expect(isOwnVoice('折扣是百分之二十', '折扣是30%。', Lang.zh), isFalse);
      expect(isOwnVoice('The price is forty eight yuan', 'The price is 48 yuan.', Lang.en), isTrue);
      expect(isOwnVoice('The price is forty five yuan', 'The price is 48 yuan.', Lang.en), isFalse);
      expect(isOwnVoice('The price is four thousand eight hundred and fifty yuan', 'The price is 4850 yuan.', Lang.en),
          isTrue, reason: 'a figure in words is no longer than in digits');
      expect(isOwnVoice('The total is 4.85 million yuan', 'The total is 4,850,000 yuan.', Lang.en), isTrue);
      expect(isOwnVoice('We need two hundred and fifty boxes', 'We need 250 boxes.', Lang.en), isTrue);
      expect(isOwnVoice('We need two hundred and fifteen boxes', 'We need 250 boxes.', Lang.en), isFalse);
      expect(isOwnVoice('bus twelve then bus fifteen', 'Bus 12 then bus 15.', Lang.en), isTrue);
      expect(isOwnVoice('bus fifteen then bus twelve', 'Bus 12 then bus 15.', Lang.en), isFalse);
      expect(isOwnVoice('We need at least twenty units', 'We need 20 units.', Lang.en), isFalse,
          reason: 'a limit is words');
      expect(isOwnVoice('fifty', 'The price is 50.', Lang.en), isTrue);
      expect(isOwnVoice('forty', 'The price is 50.', Lang.en), isFalse);
    });

    // The counted word or character is part of a figure's mark: a trailing 半 is not it, and "pcs" is "pieces".
    const otherThing = [
      ('We need 15 bags.', 'We need 15 boxes.', Lang.en), ('We need fifteen bags.', 'We need 15 boxes.', Lang.en),
      ('我们需要15袋。', '我们需要15箱。', Lang.zh), ('我们需要十五袋', '我们需要十五箱。', Lang.zh), // item 18
      ('十五袋半', '十五箱半', Lang.zh), ('我们需要3袋半。', '我们需要3箱半。', Lang.zh), // round 2
      ('我们需要三袋半', '我们需要3箱半。', Lang.zh), ('We need 15 pallets.', 'We need 15 pcs.', Lang.en),
      ('We need 15 sets.', 'We need 15 pieces.', Lang.en), ('我们需要十五箱', '我们需要十五箱半。', Lang.zh),
      ('我们需要两打半', '我们需要两箱半。', Lang.zh), ('We need 15 cartons', 'We need fifteen boxes.', Lang.en),
    ];
    const sameThing = [
      ('We need fifteen boxes', 'We need 15 boxes.', Lang.en), ('我们需要十五箱', '我们需要15箱。', Lang.zh), // item 18
      ('We need 15 pieces.', 'We need 15 pcs.', Lang.en), // round 2
      ('We need 15 pcs.', 'We need 15 pieces.', Lang.en), ('We need fifteen pieces', 'We need 15 pcs.', Lang.en),
      ('十五箱半', '十五箱半', Lang.zh), ('我们需要三箱半', '我们需要3箱半。', Lang.zh), ('我们需要两打半', '我们需要两打半。', Lang.zh),
      ('We need fifteen kilograms.', 'We need 15 kg.', Lang.en), ('我们需要十五公斤', '我们需要15千克。', Lang.zh),
      ('We need 15 boxes and 3 bags', 'We need 15 boxes and 3 bags.', Lang.en),
    ];
    for (final (table, own) in [(otherThing, false), (sameThing, true)]) {
      test(own ? 'a figure of the same counted thing, said another way, is the voice' : 'a figure of another '
          'counted thing is another figure: "15 bags" after "15 boxes" is a person', () {
        for (final (heard, voice, lang) in table) {
          expect(isOwnVoice(heard, voice, lang), own, reason: '"$heard" after the voice "$voice"');
        }
      });
    }

    test('a word or two counts only as the very end of the voice', () {
      expect(isOwnVoice('this', 'What is this?', Lang.en), isTrue);
      expect(isOwnVoice('that one', 'I want that one.', Lang.en), isTrue);
      expect(isOwnVoice('你好', '你好。', Lang.zh), isTrue);
      expect(isOwnVoice('OK.', 'OK.', Lang.en), isTrue, reason: 'the price of the rule: a bare "OK."');
      expect(isOwnVoice('what is', 'What is this?', Lang.en), isFalse, reason: 'its beginning');
      expect(isOwnVoice('yes', 'What is this?', Lang.en), isFalse);
      expect(isOwnVoice('40', 'The price is 50.', Lang.en), isFalse);
    });

    // A short answer (under 4 Han characters or 3 words) after a negation in the three characters or two words before
    // it answers the voice; 别 inside 分别, 特别, 区别 and the like is no negation.
    const kept = [
      ('可以。', '不可以。', Lang.zh), ('可以', '我们不可以。', Lang.zh), ('有。', '没有。', Lang.zh), // item 17
      ('Allowed.', 'Not allowed.', Lang.en), ('ship it', "Don't ship it.", Lang.en), // item 17
      ('发货', '不要发货', Lang.zh), ('区别', '没有区别', Lang.zh), // round 2
      ('发货。', '我们不要发货。', Lang.zh), ('付款', '先别付款。', Lang.zh), ('来了', '他还没来了', Lang.zh),
      ('完成', '还未完成。', Lang.zh), ('同意', '我们不太同意。', Lang.zh), ('付款', '别分别付款', Lang.zh),
      ('boxes', 'No more boxes.', Lang.en), ('ready', 'Not quite ready.', Lang.en),
      ('ship it', 'Do not ship it.', Lang.en),
      ('that one', 'I do not want that one.', Lang.en), // item 17 had it dropped: "not" is the second word before
      ('发货', '这个，别发货。', Lang.zh), ('计划', '未计划', Lang.zh), // clean-up: 别 after punctuation, 未 alone
      ('left', 'There are not 200 left', Lang.en), // clean-up: "not" is the second word said before
      ('来过', '他从未来过。', Lang.zh), ('two hundred', 'Not 200.', Lang.en), // last corrections, P-C
      ('two hundred', 'It is not 200.', Lang.en), ('10 dollars', r'Not $10.', Lang.en),
      (r'$45', 'Not forty five dollars.', Lang.en),
    ];
    const dropped = [
      ('可以', '我们明天可以。', Lang.zh), // item 17
      ('付款', '分别付款', Lang.zh), // round 2
      ('付款。', '我们分别付款。', Lang.zh), ('好吃', '特别好吃。', Lang.zh), ('注意', '特别注意', Lang.zh),
      ('大', '区别大。', Lang.zh), ('处理', '个别处理。', Lang.zh), ('一样', '级别一样。', Lang.zh), ('付款', '不用了先付款', Lang.zh),
      ('你好', '你好。', Lang.zh), ('this', 'What is this?', Lang.en), ('that one', 'I want that one.', Lang.en),
      ('ship it', 'We will ship it.', Lang.en), ('that one', 'Not today, I want that one.', Lang.en),
      ('发货', '个别发货。', Lang.zh), // clean-up
    ];
    // A known gap (P-C of the last corrections): the voice's own words heard back are kept here, as a person, because
    // a negation-like word or a figure stands close before them. When in doubt the guard keeps.
    const keptThoughOwn = [('计划', '未来计划', Lang.zh), ('left', 'There are not two hundred boxes left', Lang.en)];
    test('a known gap: the own words of the voice after 未来, or after "not" and a figure in words, are kept', () {
      for (final (heard, voice, lang) in keptThoughOwn) {
        expect(isOwnVoice(heard, voice, lang), isFalse, reason: '"$heard" after the voice "$voice"');
      }
    });
    for (final (table, own) in [(kept, false), (dropped, true)]) {
      test(own ? 'a short answer with no negation close before it is the end of the voice' : 'a short answer after a '
          'negation is a person', () {
        final wrong = [
          for (final (h, v, lang) in table) if (isOwnVoice(h, v, lang) != own) '"$h" after the voice "$v"',
        ];
        expect(wrong, isEmpty);
      });
    }
  });

  group('The echo guard', () {
    test('only a sentence that began no later than 1 s after a voice\'s audio ended can be its echo', () {
      final clock = _Clock();
      final guard = EchoGuard(clock);
      final s1 = _sentence('s1', Lang.en); // heard in English, voiced in Mandarin
      clock.nowMs = 10000;
      guard.playing(s1, () => '早上好，你好吗？');
      const echo = '早上好你好吗';
      expect(guard.echoOf(echo, Lang.zh, 10200, 11500), s1, reason: 'while it plays');
      expect(guard.echoOf(echo, Lang.en, 10200, 11500), isNull, reason: 'another language');
      expect(guard.echoOf(echo, Lang.zh, 8000, 9400), isNull, reason: 'spoken before the voice');
      // Its last audio goes to the output at 10.6 s with 400 ms still to play: it ends at 11.0 s,
      // however long its stream stays open and whenever the queue notices that it has played out.
      guard.sounding('s1', 300);
      clock.nowMs = 10600;
      guard.sounding('s1', 400);
      clock.nowMs = 14000;
      expect(guard.echoOf(echo, Lang.zh, 12000, 13000), s1, reason: '1 s after the audio; the stream is open');
      expect(guard.echoOf(echo, Lang.zh, 12100, 13000), isNull, reason: '1.1 s after the audio: a person');
      guard.ended('s1');
      clock.nowMs = 20000;
      expect(guard.echoOf(echo, Lang.zh, 11900, 13000), s1, reason: 'began 0.9 s after the voice ended');
      expect(guard.echoOf(echo, Lang.zh, 12000, 13000), s1, reason: 'began 1 s after it');
      expect(guard.echoOf(echo, Lang.zh, 12100, 13000), isNull, reason: 'began 1.1 s after it: a person');
      expect(guard.echoOf('你好吗', Lang.zh, 11900, 12400), s1, reason: 'its last words, in the same 1 s');
      expect(guard.echoOf('你好吗', Lang.zh, 12100, 12600), isNull);
      expect(guard.echoOf(echo, Lang.zh, 16900, 18000), isNull, reason: '5.9 s after the voice');
    });

    test('a sentence that ended before the first audio of a voice went to the output is never its echo', () {
      final clock = _Clock();
      final guard = EchoGuard(clock);
      final s1 = _sentence('s1', Lang.zh); // heard in Mandarin, voiced in English
      clock.nowMs = 10000;
      guard.playing(s1, () => 'OK.');
      expect(guard.echoOf('OK.', Lang.en, 9300, 9700), isNull, reason: 'a person, 300 ms before the voice');
      expect(guard.echoOf('OK.', Lang.en, 9300, 9999), isNull, reason: 'ended 1 ms before the voice');
      expect(guard.echoOf('OK.', Lang.en, 9700, 10400), isNull, reason: 'the person started 300 ms earlier');
      expect(guard.echoOf('OK.', Lang.en, 9920, 9999), isNull, reason: 'inside the lead-in but entirely before audio');
      expect(guard.echoOf('OK.', Lang.en, 10100, 10500), s1, reason: 'while it plays');
    });

    for (final (reply, lang, lead) in [('OK.', Lang.en, 328), ('可以', Lang.zh, 678),
        ('Meet me in Bolton.', Lang.en, 300)]) {
      test('keeps "$reply" starting $lead ms before the output even with trailing recognition silence', () {
        final guard = EchoGuard(_Clock()..nowMs = 10000);
        final voice = _sentence('s1', lang.other);
        guard.playing(voice, () => reply);
        guard.sounding('s1', 800);
        expect(guard.echoOf(reply, lang, 10000 - lead, 10400), isNull);
        expect(guard.echoOf(reply, lang, 9849, 10400), isNull);
        for (final start in [9850, 9920, 10100]) {
          expect(guard.echoOf(reply, lang, start, 10400), same(voice), reason: 'echo onset at $start ms');
        }
      });
    }

    test('the two early replies each get a translated card when their final sample overlaps the output', () {
      for (final (source, reply, lead) in [('好的。', 'OK.', 328), ('All right.', '可以', 678)]) {
        fakeAsync((time) {
          // First sentence ends at 1600 ms. Its translated voice starts at 2800 ms.
          // The reply's final sample includes silence through 3100 ms.
          final h = Harness(time, [
            Utterance(source, at: 1, seconds: 0.6),
            Utterance(reply, at: (2800 - lead) / 1000, seconds: (300 + lead) / 1000),
          ]);
          h.translator.answers[source] = reply;
          h.start();
          h.run(7);
          h.stop();
          final first = h.sentence(source);
          expect(first.speechEndMs + first.firstAudioMs!, 2800);
          expect(h.sentences.map((s) => (s.heard, s.state)),
              [(source, SentenceState.played), (reply, SentenceState.played)]);
          expect(h.sentence(reply).speechEndMs, 3100);
          expect(h.memory.traces('ignored'), isEmpty);
          h.drain();
        });
      }
    });

    test('in a call: a person says the word of a voice and ends 200 ms before that voice starts: kept', () {
      fakeAsync((async) {
        // The voice of 好的。 says "OK." from 2.8 s. A person says "OK." from 2.1 to 2.6 s.
        final h = Harness(async, [
          Utterance('好的。', at: 1.0, seconds: 0.6),
          Utterance('OK.', at: 2.1, seconds: 0.5),
        ]);
        h.translator.answers['好的。'] = 'OK.';
        h.start();
        h.run(8);
        h.stop();
        final first = h.record('好的。');
        expect((first['speech_end_mono_ms'] as int) + (first['first_audio_mixer_ms'] as int), 2800);
        expect(h.memory.traces('ignored').map((r) => r['reason']), isEmpty);
        expect(h.sentences.map((s) => (s.heard, s.state)),
            [('好的。', SentenceState.played), ('OK.', SentenceState.played)]);
        expect(h.record('OK.')['speech_end_mono_ms'], 2600);
        h.drain();
      });
    });

    test('a voice cut short ends when it was cut, not when its audio would have run out', () {
      final clock = _Clock();
      final guard = EchoGuard(clock);
      final s1 = _sentence('s1', Lang.en);
      clock.nowMs = 10000;
      guard.playing(s1, () => '早上好，你好吗？');
      clock.nowMs = 10600;
      guard.sounding('s1', 3000); // would play until 13.6 s
      clock.nowMs = 11000;
      guard.ended('s1'); // cleared from its ear (the 4 s rule, or Stop)
      clock.nowMs = 20000;
      expect(guard.echoOf('早上好你好吗', Lang.zh, 11900, 13000), s1);
      expect(guard.echoOf('早上好你好吗', Lang.zh, 12100, 13000), isNull);
    });

    // A call in which the app's voice says [voice] from 3.7 to 4.3 s, and the microphone then
    // hears [heard] from [at] seconds.
    Harness callWith(FakeAsync async, String said, String voice, String heard, double at) {
      final h = Harness(async, [
        Utterance(said, at: 1.0, seconds: 1.5),
        Utterance(heard, at: at, seconds: 0.8),
      ]);
      h.translator.answers[said] = voice;
      h.start();
      h.run(at + 6);
      h.stop();
      expect(h.audio.endsAt[0], 4300, reason: 'the voice left the output 4.3 s into the call');
      return h;
    }

    // Item 20 of the pipeline review: clause 1 at 3.4 s, its voice from 3.7 s, clause 2 only at 5.9 s.
    test('a voice cut while its translation arrives keeps its words: heard back before the rest, an echo', () {
      for (final fault in ['loses its output', 'breaks']) {
        fakeAsync((async) {
          final h = Harness(async, [
            Utterance('Meet me in Bolton.', at: 1.0, seconds: 1.5),
            Utterance('在博尔顿见我，', at: 3.9, seconds: 0.6),
          ], speedups: const Speedups(earlyTranslation: false));
          h.translator
            ..pieces['Meet me in Bolton.'] = ['在博尔顿见我，', '好吗？']
            ..pieceGap = const Duration(milliseconds: 2500);
          if (fault == 'breaks') h.voice.breakAfterFirst.add('在博尔顿见我，');
          h.start();
          h.run(4.0);
          if (fault == 'loses its output') h.audio.stop();
          h.run(1.5); // the microphone's final at 5.0 s
          expect(h.sentence('Meet me in Bolton.').translation, isNull, reason: 'clause 2 is still to come ($fault)');
          h.run(6);
          h.stop();
          expect(h.sentences.map((s) => s.heard), ['Meet me in Bolton.'], reason: 'the voice $fault');
          expect(h.memory.traces('ignored').map((t) => (t['reason'], t['echo_of'])), [('echo', 's1')],
              reason: 'the voice $fault');
          h.drain();
        });
      }
    });

    test('a person who says the voice\'s words 6 s after it ended is kept and translated', () {
      fakeAsync((async) {
        final h = callWith(async, 'Meet me in Bolton.', '在博尔顿见我。', '在博尔顿见我。', 10.3);
        expect(h.sentences.map((s) => (s.heard, s.state)),
            [('Meet me in Bolton.', SentenceState.played), ('在博尔顿见我。', SentenceState.played)]);
        expect(h.sentences.last.translation, FakeTranslator.marked('在博尔顿见我。', Lang.en));
        expect(h.voicesIn(Lang.en), [FakeTranslator.marked('在博尔顿见我。', Lang.en)]);
        expect(h.memory.traces('ignored'), isEmpty);
        h.drain();
      });
    });

    test('the app says 你好 and a person answers 你好 2 s after it ended: kept', () {
      fakeAsync((async) {
        final h = callWith(async, 'Hello.', '你好。', '你好。', 6.3);
        expect(h.sentences.map((s) => (s.heard, s.state)),
            [('Hello.', SentenceState.played), ('你好。', SentenceState.played)]);
        expect(h.memory.traces('ignored'), isEmpty);
        h.drain();
      });
    });

    test('the app says 不可以 and a person answers 可以 while it sounds: kept', () {
      fakeAsync((async) {
        final h = callWith(async, 'That is not allowed.', '不可以。', '可以。', 3.9);
        expect(h.sentences.map((s) => (s.heard, s.state)),
            [('That is not allowed.', SentenceState.played), ('可以。', SentenceState.played)]);
        expect(h.memory.traces('ignored'), isEmpty);
        h.drain();
      });
    });

    test('the same words beginning while the voice sounds, or 0.5 s after its end, are dropped with a row', () {
      for (final (voice, at) in [('在博尔顿见我。', 3.9), ('在博尔顿见我。', 4.8), ('你好。', 3.9), ('你好。', 4.8)]) {
        fakeAsync((async) {
          final h = callWith(async, 'Meet me in Bolton.', voice, voice, at);
          final why = '"$voice" heard from $at s';
          expect(h.sentences.map((s) => s.heard), ['Meet me in Bolton.'], reason: why);
          final row = h.memory.traces('ignored').single;
          final from = (at * 16000).round();
          expect([row['reason'], row['heard_text'], row['echo_of'], row['start_sample'], row['end_sample']],
              ['echo', voice, 's1', from, from + 12800], reason: why);
          expect(h.translator.requests, hasLength(1), reason: why);
          h.drain();
        });
      }
    });

    test('a voice whose stream stays open ended when its audio did: the same words later are a person', () {
      // The voice sounds from 3.7 s, for 0.6 s or for 3 s, and its stream closes 8 s after its last
      // audio. The same words 3 s after the audio, while the stream is still open, or 0.5 s after the
      // stream has closed, are a person. Two seconds into the long voice they are its echo.
      for (final (ms, at, echo) in [(600, 7.3, false), (600, 12.0, false), (3000, 5.7, true)]) {
        fakeAsync((async) {
          const voice = '在博尔顿见我。';
          final h = Harness(async, [
            Utterance('Meet me in Bolton.', at: 1.0, seconds: 1.5),
            Utterance(voice, at: at, seconds: 0.8),
          ]);
          h.translator.answers['Meet me in Bolton.'] = voice;
          h.voice
            ..fixedMs[voice] = ms
            ..openAfter[voice] = const Duration(seconds: 8);
          h.start();
          h.run(at + 6);
          final why = '$ms ms of voice, heard from $at s';
          expect(h.audio.endsAt[0], 3700 + ms, reason: 'when the voice left the output');
          h.stop();
          expect(h.sentences.map((s) => s.heard), ['Meet me in Bolton.', if (!echo) voice], reason: why);
          expect(h.memory.traces('ignored').map((r) => r['reason']), [if (echo) 'echo'], reason: why);
          h.drain();
        });
      }
    });

    test('1.1 s after the voice ended the same words are a person', () {
      for (final voice in ['在博尔顿见我。', '你好。']) {
        fakeAsync((async) {
          final h = callWith(async, 'Meet me in Bolton.', voice, voice, 5.4);
          expect(h.sentences.map((s) => s.heard), ['Meet me in Bolton.', voice]);
          expect(h.memory.traces('ignored'), isEmpty);
          h.drain();
        });
      }
    });

    test('the row of an echo drop has the samples, when the sentence began and when the voice ended', () {
      fakeAsync((async) {
        // The voice sounds from 3.7 to 4.3 s of the call; its words are heard back from 4.8 to 5.6 s.
        final h = callWith(async, 'Meet me in Bolton.', '在博尔顿见我。', '在博尔顿见我。', 4.8);
        final row = h.memory.traces('ignored').single;
        expect([row['reason'], row['start_sample'], row['end_sample']], ['echo', 76800, 89600]);
        expect([row['speech_start_mono_ms'], row['voice_end_mono_ms']], [4800, 4300]);
        h.drain();
      });
    });

    test('the row of a sound that is no speech has its samples', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('[cough]', at: 2.0, seconds: 0.5, label: 'en')]);
        h.start();
        h.run(5);
        h.stop();
        final row = h.memory.traces('ignored').single;
        expect([row['reason'], row['heard_text'], row['start_sample'], row['end_sample']],
            ['no_speech', '[cough]', 32000, 40000]);
        h.drain();
      });
    });

    test('in a call: the voice heard back makes no card; other words and a later repeat do', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('Good morning, how are you?', at: 1.0, seconds: 2.0),
          Utterance('早上好，你好吗？', at: 4.4, seconds: 1.2), // the left earpiece, heard back
          Utterance('我很好，谢谢。', at: 7.0, seconds: 1.5),
          Utterance('早上好，你好吗？', at: 16.0, seconds: 1.5), // the partner, long after the voice
        ], speedups: const Speedups());
        h.translator.answers['Good morning, how are you?'] = '早上好，你好吗？';
        h.start();
        h.run(24);
        h.stop();

        expect(h.sentences.map((s) => s.heard), ['Good morning, how are you?', '我很好，谢谢。', '早上好，你好吗？']);
        expect(h.sentences.map((s) => s.state), everyElement(SentenceState.played));
        final ignored = h.memory.traces('ignored').single;
        expect([ignored['reason'], ignored['heard_text'], ignored['echo_of'], ignored['start_sample'],
            ignored['end_sample']],
            ['echo', '早上好，你好吗？', 's1', 70400, 89600]);
        expect(h.memory.traces('early_translation').map((t) => t['reason']), contains('echo'),
            reason: 'the early translation started on the echo was dropped unseen');
        expect(h.memory.record.sentences, hasLength(3));
        h.drain();
      });
    });
  });
}
