import 'dart:convert';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/pipeline/figures.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/turns.dart';
import 'package:live_translator_2/store/export.dart';
import 'package:live_translator_2/store/journal.dart';
import 'package:live_translator_2/ui/live_view.dart';

import 'fakes/harness.dart';

/// v1's role cases: both sides hold the same figures, but the translation swapped what they refer to ("Change 15 to
/// 50" = "50改成15"). Step 1 cannot see that; step 2 (P3b) maps the roles. Step 1 must hand each one on with
/// `rolesNeeded`.
const _stepTwo = {
  'codex_fresh_same_currency_roles', 'cheng_role_swap_mismatch', 'cheng_suffix_role_swap_mismatch', //
  'codex35_transition_from_to_reversed_mismatch', 'codex35_transition_changed_verb_reversed_mismatch',
  'codex35_sequence_rooms_reversed_mismatch', 'codex35_sequence_rooms_ranhou_reversed_mismatch',
  'v37_1a_gaicheng_reversed', 'v37_1a_jiangdao_reversed', 'v37_1a_huancheng_reversed', 'v37_1a_tiaodao_reversed',
  'v37_1a_bianwei_reversed', 'v37_1a_gaiwei_reversed', 'v37_1c_ordinal_sequence_reversed',
  'v37b_1_change_boxes_reversed_mismatch', 'v37b_1_went_up_to_reversed_mismatch',
};

const _answers = {
  'We need 48 boxes by Friday.': '我们周五之前需要45箱。',
  '价格是每件四十八块。': 'The price is 48 yuan per piece.',
  'Good morning.': '早上好。',
  'Then 300 more next month.': '下个月再要300个。',
};

/// One call on fake time with [check] as its figure check, after Stop.
Harness _call(FakeAsync async, FigureChecker? check) {
  final h = Harness(async, [
    Utterance('We need 48 boxes by Friday.', at: 1.0, seconds: 2.0),
    Utterance('价格是每件四十八块。', at: 4.0, seconds: 1.5),
    Utterance('Good morning.', at: 6.5, seconds: 1.0),
    Utterance('Then 300 more next month.', at: 8.5, seconds: 2.0),
  ], figureCheck: check);
  h.translator.answers.addAll(_answers);
  h.start();
  h.run(20);
  h.stop();
  return h;
}

/// What the sentences and playback did: state, reason, text and voice times, the voice requests and the audio per lane.
List<Object?> _playback(Harness h) => [
      for (final s in h.sentences) '${s.id} ${s.state} ${s.reason} ${s.firstTextMs} ${s.firstAudioMs}',
      h.voice.requests.map((r) => r.text).toList(),
      [...h.audio.pushedMs, ...h.audio.endsAt],
    ];

Iterable<Map<String, Object?>> _figureRows(Harness h) => h.memory.rows.where((r) => r.containsKey('figures'));

void main() {
  test('v1 number guard vectors: every case, every field', () {
    final vectors = (jsonDecode(File('test/data/number_guard_vectors.json').readAsStringSync()) as List<Object?>)
        .cast<Map<String, Object?>>();
    expect(vectors, hasLength(615));
    final failures = <String>[];
    String bag(Object? list) => ([for (final x in list as List<Object?>) '$x']..sort()).join(' | ');
    for (final v in vectors) {
      final name = v['name'] as String, r = checkFigures(v['source'] as String, v['target'] as String);
      void check(String field, bool ok) {
        if (ok) return;
        failures.add('$name ($field): heard ${r.heard}, translated ${r.translated}, missing ${r.missing}, '
            'extra ${r.extra}, roles needed ${r.rolesNeeded}');
      }

      if (_stepTwo.contains(name)) {
        check('step 2 case', v['expect_mismatch'] == true && !r.differ && r.rolesNeeded);
      } else {
        check('mismatch', r.differ == v['expect_mismatch']);
      }
      if (v['expect_source_numbers'] != null) check('source', bag(r.heard) == bag(v['expect_source_numbers']));
      if (v['expect_missing'] != null) check('missing', bag(r.missing) == bag(v['expect_missing']));
      if (v['expect_extra'] != null) check('extra', bag(r.extra) == bag(v['expect_extra']));
      if (v['expect_unresolved'] == true) check('unresolved', r.rolesNeeded);
    }
    expect(failures, isEmpty, reason: failures.join('\n'));
  });

  test('number words and numerals in both languages read as one figure', () {
    String read(String text) => readFigures(text).map((f) => f.canonical).join(', ');
    expect(read('4.85 million yuan'), '4850000 CNY');
    expect(read('485万元'), '4850000 CNY');
    expect(read('two hundred and fifty boxes'), '250');
    expect(read('两万五千块'), '25000 CNY');
    expect(read('三百五'), '350');
    expect(read('百分之三十'), '30%');
    expect(read('他一米八'), '1.8 m');
    expect(read('1,250.5 kg'), '1250.5 kg');
    expect(read('下午三点半'), '15:30');
    expect(read('at least 20 units'), '>=20');
    expect(checkFigures('We need 48 yuan.', '我们需要四十八块。').differ, isFalse);
    expect(checkFigures('We need 48 yuan.', '我们需要四十五块。').toJson(), {
      'verdict': 'differ',
      'heard': ['48 CNY'],
      'translated': ['45 CNY'],
      'missing': ['48 CNY'],
      'extra': ['45 CNY'],
      'roles_needed': false,
    });
    expect(hasFigures('一个人'), isFalse);
    expect(hasFigures('Thank you.'), isFalse);
  });

  test('digits straight after a currency code are read: RMB500, USD100, CNY4850', () {
    String read(String text) => readFigures(text).map((f) => f.canonical).join(', ');
    expect([read('RMB500'), read('USD100'), read('CNY4850'), read('rmb 500')],
        ['500 CNY', '100 USD', '4850 CNY', '500 CNY']);
    for (final (heard, translation) in const [
      ('一共五百块。', 'Total is RMB500.'), ('USD100', '100美元'), ('CNY4850', '4850元'),
      ('It costs RMB500.', '价格是RMB500。'),
    ]) {
      expect(checkFigures(heard, translation).differ, isFalse, reason: '$heard / $translation');
    }
    expect(checkFigures('5箱，RMB500。', '5 boxes, RMB800.').toJson(), containsPair('missing', ['500 CNY']));
  });

  test('digits straight after other letters are not read: B2B, A4, T3, MP3 and the like are as before item 22', () {
    // (heard, translation, heard figures, translated figures), all the same as before 9b2bb28.
    const none = <String>[];
    for (final (heard, translation, a, b) in const [
      ('B2B sales', '企业对企业销售', none, none), ('Model A4 paper', 'A4纸', none, none),
      ('the T3 terminal', 'T3航站楼', none, none), ('We sell MP3 players.', '我们卖MP3播放器。', none, none),
      ('4G network', '4G网络', ['4 g'], ['4 g']), ('5G phones', '5G手机', ['5 g'], ['5 g']),
      ('the new iPhone15', '新的iPhone15', none, none), ('COVID19 rules', 'COVID19规定', none, none),
      ('Q3 sales', '第三季度销售', ['Q3'], ['Q3']), ('H1 results', '上半年业绩', none, none),
      ('B2C and B2B', 'B2C和B2B', none, none), ('the A380 plane', 'A380飞机', none, none),
      ('Room B12', 'B12房间', none, none), ('Model X5 costs 500 yuan.', 'X5型号500元。', ['500 CNY'], ['500 CNY']),
    ]) {
      final r = checkFigures(heard, translation);
      expect([r.heard, r.translated, r.differ, r.rolesNeeded], [a, b, false, false], reason: '$heard / $translation');
    }
    expect(checkFigures('B2B sales', '企业对企业销售，2家').extra, ['2'], reason: 'a figure only in the translation');
  });

  test('a written-out one with a unit is a figure: "wait one hour" is not "等一分钟"', () {
    expect(checkFigures('Wait one hour.', '等一分钟。').differ, isTrue);
    expect(checkFigures('等一分钟。', 'Wait one hour.').differ, isTrue);
    expect(checkFigures('Wait one hour.', '等一个小时。').differ, isFalse);
    expect(checkFigures('Wait an hour.', '等一个小时。').differ, isFalse);
  });

  // Each way Chinese says a time unit the reader knows is that unit; "a minute" and "an hour" stay articles.
  test('"one hour" is 一个钟头 too: every Chinese way of saying a time unit, against "one" and that unit', () {
    for (final (a, b) in const [
      ('Wait one hour.', '等一个钟头。'), ('one hour', '一钟头'), ('one hour', '一个钟头'), ('one hour', '一个小时'),
      ('one hour', '一小时'), ('one minute', '一分钟'), ('one day', '一天'), ('one second', '一秒'),
      ('one second', '一秒钟'), ('two hours', '两个钟头'), ('2 hours', '两个钟头'), ('1 hour', '一个钟头'),
      ('an hour', '一个钟头'), ('half an hour', '半个钟头'), ('half an hour', '半小时'), ('two minutes', '两分钟'),
      ('on the 3rd', '3日'), ('the first day', '一日'), ('ten seconds', '十秒钟'),
      ('Wait one second.', '等一下。'), ('Wait a minute.', '等一下。'), ('one hour', '六十分钟'),
    ]) {
      expect(checkFigures(a, b).differ, isFalse, reason: '$a / $b');
      expect(checkFigures(b, a).differ, isFalse, reason: '$b / $a');
    }
    for (final (a, b) in const [
      ('Wait one hour.', '等一分钟。'), ('Wait one hour.', '等两个钟头。'), ('two hours', '三个钟头'), ('two hours', '两天'),
      ('one day', '一个钟头'), ('one day', '1号'), ('on the 3rd', '3天'), ('3 days', '3号'), ('one minute', '一个钟头'),
    ]) {
      expect(checkFigures(a, b).differ, isTrue, reason: '$a / $b');
    }
    // 日 after a number is the date, as at 56ea5d7, so a date taken for a duration is caught ("seven days" against
    // 本月七日). A known gap: "3 days" / 3日, "three days" / 三日 and "one day" / 一日 differ too, though 日 may be days.
    for (final (a, b) in const [
      ('Ship in seven days', '本月七日发货'), ('3 days', '3日'), ('three days', '三日'), ('one day', '一日'),
    ]) {
      expect(checkFigures(a, b).differ, isTrue, reason: '$a / $b');
      expect(checkFigures(b, a).differ, isTrue, reason: '$b / $a');
    }
  });

  // A known gap, pinned as at 56ea5d7: weeks, months, years and cents are no units of this reader. Two rounds of
  // making them units each gave new false alarms on correct phrases (two weekends / 两个周末, 上半月), so they were
  // taken out again. A changed week, month, year or cent unit is not caught here: "3 months" / 三年, "two weeks" /
  // 两个月, "5 years" / 五个月, "3 dollars" / 3美分 and "50 cents" / 五十块 are the same. The part that asks the model
  // (P3b) is where such a change can be caught.
  test('weeks, months, years and cents are no units: each pair gives what it gave at 56ea5d7 (a known gap)', () {
    const same = (false, false), differ = (true, false), roles = (false, true);
    for (final (a, b, want) in const [
      ('We worked two weekends', '我们工作了两个周末', same), ('It takes two cycles.', '需要两个周期。', same),
      ('1 weekend', '一个周末', same), ('Sales rose in the first half of the month', '上半月销量上升', same),
      ('Delivery is in the latter half of the month.', '交货在下半月。', same),
      ('1 week for samples and 14 days for production.', '样品两周，生产7天。', differ), // 14 days against 7 days
      ('Ship in two weeks and pay in three days', '三天后发货，两周后付款', same), // the swap is not seen
      ('half a month', '半个月', same), ('3.5 months', '三个半月', same), ('1.5 months', '一个半月', same),
      ('two weeks', '两个周', same), ('2 weeks', '2个周', same), ('fifty US cents', '五十美分', same),
      ('5 cents', '五分钱', same), ('3 months', '三个月', same), ('two weeks', '两周', same), ('two weeks', '两个星期', same),
      ('5 years', '五年', same), ('50 cents', '50美分', same), ('two weeks', '两个礼拜', same), ('two weeks', '两星期', same),
      ('one week', '一个星期', same), ('one week', '一周', same), ('3 weeks', '三周', same), ('half a month', '半月', same),
      ('3 months', '3个月', same), ('one month', '一个月', same), ('13 months', '13个月', same),
      ('six months', '六个月', same), ('in March', '三月', same), ('5 cents', '五分', same), ('5 points', '五分', same),
      ('1 cent', '一分钱', same), ('one cent', '一美分', same), ('99 cents', '九十九美分', same),
      ('5 minutes', '五分钟', same), ('two or three weeks', '两三周', roles), ('two or three months', '两三个月', roles),
      ('two or three days', '两三天', same), ('half a month', '半个小时', differ), ('two weeks', '两天', differ),
      ('two weeks', '三个星期', differ), // not caught (the gap):
      ('3 months', '三年', same), ('two weeks', '两个月', same), ('5 years', '五个月', same), ('3 months', '三周', same),
      ('one month', '一周', same), ('1.5 months', '一个半星期', same), ('3 dollars', '3美分', same),
      ('50 cents', '五十块', same),
    ]) {
      // The figures missing and extra from the first to the second, as at 56ea5d7 (the other way they swap); none
      // in every other pair.
      const figures = {
        '1 week for samples and 14 days for production. / 样品两周，生产7天。': (['1', '14 day'], ['2', '7 day']),
        'half a month / 半个小时': (<String>[], ['0.5 hr']), 'two weeks / 两天': (['2'], ['2 day']),
        'two weeks / 三个星期': (['2'], ['3']),
      };
      final (missing, extra) = figures['$a / $b'] ?? (const <String>[], const <String>[]);
      for (final (x, y, m, e) in [(a, b, missing, extra), (b, a, extra, missing)]) {
        final r = checkFigures(x, y);
        expect((r.differ, r.rolesNeeded), want, reason: '$x / $y');
        expect([r.missing, r.extra], [m, e], reason: '$x / $y: missing and extra');
      }
    }
  });

  test('the reader never throws: a decimal followed by 点 and a digit or numeral', () {
    for (final t in ['3.5点5', '选2.5点一下', '指数涨了3.5点5月以来最高', '0.25点1年期', '2.5点三', '３．５点５', '0.5零点五']) {
      expect(() => readFigures(t), returnsNormally, reason: t);
      expect(() => checkFigures(t, 'It rose 3.5 points.'), returnsNormally, reason: t);
    }
  });

  test('a sentence the reader once threw on, said while a voice sounds, is a card, in History and in the export', () {
    fakeAsync((async) {
      const en = 'Hello, how are you doing today?', zh = '指数涨了3.5点5月以来最高。';
      final h = Harness(async, [Utterance(en, at: 1.0, seconds: 1.5), Utterance(zh, at: 4.2, seconds: 1.5)]);
      h.translator.answers[en] = '你好，你今天过得怎么样？';
      h.voice.fixedMs['你好，你今天过得怎么样？'] = 3000;
      h.start();
      h.run(15);
      h.stop();
      expect(h.records.map((r) => r['state']), ['played', 'played']);
      expect(h.sentence(zh).hasFigures, isTrue);
      expect(h.records.map(figureMark), [null, null]);
      expect(renderMarkdown(h.memory.record), contains(zh));
      h.drain();
    });
  });

  group('The figure check in a call', () {
    test('runs once a translation is final: one row per sentence with figures, read by History and the export', () {
      fakeAsync((async) {
        final h = _call(async, checkFigures);
        expect(_figureRows(h).map((r) => r['id']), ['s1', 's2', 's4']);
        expect(h.record('We need 48 boxes by Friday.')['figures'], {
          'verdict': 'differ',
          'heard': ['48', 'WD5'],
          'translated': ['WD5', '45'],
          'missing': ['48'],
          'extra': ['45'],
          'roles_needed': false,
        });
        expect(h.record('价格是每件四十八块。')['figures'], containsPair('verdict', 'same'));
        expect(h.record('Good morning.').containsKey('figures'), isFalse);
        final translatedRow = h.memory.rows.indexWhere((r) => r['id'] == 's1' && r.containsKey('translated_text'));
        expect(h.memory.rows.indexOf(_figureRows(h).first), greaterThan(translatedRow));
        expect(h.sentence('We need 48 boxes by Friday.').figures!.differ, isTrue);
        expect(h.records.map(figureMark), ['Figures differ', null, null, null]);
        expect(renderMarkdown(h.memory.record), contains('| played Figures differ |'));
        h.drain();
      });
    });

    test('first audio comes at the same time with the check on as off; a slow or failing check changes nothing', () {
      List<Object?> playback(FigureChecker? check, [void Function(Harness h)? also]) {
        late List<Object?> out;
        fakeAsync((async) {
          final h = _call(async, check);
          out = _playback(h);
          also?.call(h);
          h.drain();
        });
        return out;
      }

      final off = playback(null, (h) {
        expect(h.sentences.map((s) => s.state).toSet(), {SentenceState.played});
        expect(_figureRows(h), isEmpty);
      });
      expect(playback(checkFigures), off);
      expect(
          playback((a, b) => Future.delayed(const Duration(seconds: 4), () => checkFigures(a, b)),
              (h) => expect(_figureRows(h).map((r) => r['id']), ['s1', 's2', 's4'])),
          off);
      expect(playback((a, b) => throw StateError('figure check failed (fake)'), (h) {
        expect(_figureRows(h), isEmpty);
        expect(h.memory.traces('figures').map((t) => t['id']), ['s1', 's2', 's4']);
        expect(h.sentences.where((s) => s.figures != null), isEmpty);
      }), off);
    });

    test('a check still running at Stop gets the stop grace, then its result is dropped', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('We need 48 boxes.', at: 1.0, seconds: 2.0)],
            figureCheck: (a, b) => Future.delayed(const Duration(seconds: 30), () => checkFigures(a, b)));
        h.translator.answers['We need 48 boxes.'] = '我们需要45箱。';
        h.start();
        h.run(4.5);
        expect(h.sentence('We need 48 boxes.').translation, '我们需要45箱。');
        h.stop();
        async.elapse(const Duration(seconds: 40));
        expect(h.memory.rows.last['type'], 'session_end');
        expect(_figureRows(h), isEmpty);
        expect(h.records.map(figureMark), ['figures pending']);
        h.drain();
      });
    });

    // Item 38 of the pipeline review: the translation at 3.9 s, a check of 500 ms, Stop at 4.0 s.
    test('a check still running at Stop that ends inside the grace is written before session_end', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('We need 48 boxes.', at: 1.0, seconds: 2.0)],
            figureCheck: (a, b) => Future.delayed(const Duration(milliseconds: 500), () => checkFigures(a, b)));
        h.translator.answers['We need 48 boxes.'] = '我们需要45箱。';
        h.start();
        h.run(4.0);
        expect(h.sentence('We need 48 boxes.').translation, '我们需要45箱。');
        expect(_figureRows(h), isEmpty, reason: 'the check is still running');
        h.stop();
        expect(h.memory.rows.last['type'], 'session_end');
        expect(_figureRows(h), hasLength(1), reason: 'Stop waited for it');
        expect(h.records.map(figureMark), ['Figures differ']);
        h.drain();
      });
    });

    testWidgets('the live card shows figures pending until the check, then a red Figures differ', (tester) async {
      final s = Sentence(id: 's1', lang: Lang.en, heard: 'We need 48 boxes.', startSample: 0, endSample: 0,
          speechEndMs: 0)
        ..translation = '我们需要45箱。';
      final turn = Turn('t1', Lang.en, 0)..sentences.add(s);
      Future<void> show() => tester.pumpWidget(MaterialApp(home: Scaffold(body: TurnCard(turn: turn))));
      await show();
      expect(find.text('figures pending'), findsOneWidget);
      expect(find.text('Figures differ'), findsNothing);
      s.figures = checkFigures(s.heard, s.translation!);
      await show();
      expect(find.text('figures pending'), findsNothing);
      expect(tester.widget<Tag>(find.widgetWithText(Tag, 'Figures differ')).warning, isTrue);
      s.figures = checkFigures(s.heard, '我们需要48箱。');
      await show();
      expect(find.text('Figures differ'), findsNothing);
      expect(find.text('figures pending'), findsNothing); // no green mark before step 2
    });

    test('the History and export mark comes from the journal row', () {
      String row(Map<String, Object?> r) => jsonEncode(r);
      final call = CallRecord.fold('c', [
        row({'type': 'sentence', 'id': 's1', 'turn_id': 't1', 'speaker': 1, 'heard_text': 'We need 48 boxes.'}),
        row({'type': 'sentence_update', 'id': 's1', 'translated_text': '我们需要45箱。', 'state': 'played'}),
        row({'type': 'sentence_update', 'id': 's1', 'figures': checkFigures('We need 48 boxes.', '我们需要45箱。').toJson()}),
        row({'type': 'sentence', 'id': 's2', 'turn_id': 't1', 'speaker': 1, 'heard_text': 'Then 300 more.'}),
        row({'type': 'sentence_update', 'id': 's2', 'translated_text': '再要300个。', 'state': 'played'}),
        row({'type': 'sentence', 'id': 's3', 'turn_id': 't1', 'speaker': 1, 'heard_text': 'Thanks.'}),
      ]);
      expect(call.sentences.map(figureMark), ['Figures differ', 'figures pending', null]);
      final md = renderMarkdown(call);
      expect(md, contains('| played Figures differ |'));
      expect(md, contains('| played figures pending |'));
    });
  });
}
