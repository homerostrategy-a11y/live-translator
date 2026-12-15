/// Show Partner on the real screen: a live call on fake stages, a fake microphone and a fake output, run by the
/// app's own controller. Nothing reaches a provider, a device or a speaker. The sentences are made up.
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/config/paths.dart';
import 'package:live_translator_2/pipeline/clock.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/ui/app.dart';
import 'package:live_translator_2/ui/controller.dart';
import 'package:live_translator_2/ui/partner_view.dart';

import 'fakes/harness.dart';

/// The pipeline clock on the widget test's fake time.
class _TesterClock implements Clock {
  _TesterClock(this.tester) : _start = tester.binding.clock.now();

  final WidgetTester tester;
  final DateTime _start;

  @override
  int get nowMs => tester.binding.clock.now().difference(_start).inMilliseconds;

  @override
  DateTime get wallNow => tester.binding.clock.now();
}

/// A live call of [script] with [translator] (and [voice]), started, on the app's main screen.
Future<AppController> startCall(WidgetTester tester, List<Utterance> script, FakeTranslator translator,
    {FakeVoice? voice}) async {
  tester.view.physicalSize = const Size(1100, 800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final dir = Directory.systemTemp.createTempSync('lt2_partner_');
  addTearDown(() => dir.deleteSync(recursive: true));
  final clock = _TesterClock(tester);
  final controller = AppController(
    paths: AppPaths.inFolder(dir, Directory(joinPath(dir.path, 'sessions'))),
    clock: clock,
    backend: FakeAudio(clock),
    ops: FileOps(pause: (_) {}),
    windows: true,
    stages: (keys, settings) => (
      recognizer: FakeRecognizer(script),
      translator: translator,
      voice: voice ?? FakeVoice(),
      prices: const StagePrices(),
      setup: const {'endpoint_host': 'fake'},
      close: () {},
    ),
    mic: (before) => FakeMic(),
  );
  expect(controller.saveKey('sk-fake-key-for-tests'), isNull);
  await tester.pumpWidget(LiveTranslatorApp(controller: controller));
  await tester.tap(find.byKey(const ValueKey('start-stop')));
  return controller;
}

Future<void> wait(WidgetTester tester, double seconds) async {
  for (var ms = 0; ms < seconds * 1000; ms += 100) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// Stops the call and lets the fakes' leftover timers run out.
Future<void> stopCall(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('start-stop')));
  await wait(tester, 3);
  await tester.pump(const Duration(seconds: 15));
}

Finder onPartner(Finder what) => find.descendant(of: find.byType(PartnerView), matching: what);

/// A 360 x 780 phone whose navigation bar covers the bottom [inset] pixels, as Android 17 gives it to the app: the
/// view's padding and view padding, which the app's `MediaQuery` carries.
void phone(WidgetTester tester, double inset) {
  tester.view.physicalSize = const Size(360, 780);
  tester.view.devicePixelRatio = 1.0;
  tester.view.padding = FakeViewPadding(bottom: inset);
  tester.view.viewPadding = FakeViewPadding(bottom: inset);
  addTearDown(tester.view.reset);
}

/// Scrolls the scroll view of [screen] to its end and gives the bottom edge of [last] on the screen.
Future<double> bottomAtEnd(WidgetTester tester, Finder screen, Finder last) async {
  final scroll = find.descendant(of: screen, matching: find.byType(Scrollable)).first;
  final position = tester.state<ScrollableState>(scroll).position;
  do { // a lazy list knows its full length only once its end is built
    position.jumpTo(position.maxScrollExtent);
    await tester.pump();
  } while (position.pixels != position.maxScrollExtent);
  return tester.getBottomLeft(last).dy;
}

void main() {
  testWidgets('toolbar Show Partner stays on the Chinese translation when the Mandarin speaker answers',
      (tester) async {
    final c = await startCall(tester, [
      Utterance('Please sit down.', at: 1, seconds: 1),
      Utterance('谢谢。', at: 7, seconds: 1),
    ], FakeTranslator(answers: {'Please sit down.': '请坐。', '谢谢。': 'Thank you.'}));
    await wait(tester, 5);
    await tester.tap(find.byTooltip('Show Partner'));
    await wait(tester, 0.6);
    expect(onPartner(find.text('请坐。')), findsOneWidget);
    await wait(tester, 5);
    expect(c.session!.book.turns.last.translation, 'Thank you.');
    expect(onPartner(find.text('请坐。')), findsOneWidget);
    expect(onPartner(find.text('Thank you.')), findsNothing);
    await tester.pageBack();
    await wait(tester, 0.6);
    await stopCall(tester);
  });

  testWidgets('a translation whose figures differ carries the mark on Show Partner too', (tester) async {
    await startCall(
        tester,
        [Utterance('The price is 15 yuan.', at: 1.0, seconds: 1.5)],
        FakeTranslator(answers: {'The price is 15 yuan.': '价格是50元。'}));
    await wait(tester, 5);
    expect(find.text('Figures differ'), findsOneWidget, reason: 'the Speakers card has the mark');

    await tester.tap(find.byTooltip('Show Partner'));
    await wait(tester, 0.6);
    expect(onPartner(find.text('价格是50元。')), findsOneWidget);
    expect(onPartner(find.textContaining('Figures differ')), findsOneWidget);
    expect(onPartner(find.textContaining('数字可能有误')), findsOneWidget, reason: 'the partner reads Chinese');

    await tester.pageBack();
    await wait(tester, 0.6);
    await stopCall(tester);
  });

  testWidgets('Show Partner follows the newest sentence of Speaker 1, also while it has no translation or gets none',
      (tester) async {
    const first = 'The price is 200 yuan.', second = 'Actually make it 300 yuan.';
    const third = 'We ship on Monday.', fourth = 'Send the invoice too.';
    final translator = FakeTranslator(answers: {first: '价格是200元。', third: '我们星期一发货。'})
      ..slow[second] = const Duration(milliseconds: 1500)
      ..failing.addAll([second, fourth]);
    await startCall(
        tester,
        [
          Utterance(first, at: 1.0, seconds: 1.5),
          Utterance(second, at: 6.0, seconds: 1.5),
          Utterance(third, at: 14.0, seconds: 1.0),
          Utterance(fourth, at: 15.6, seconds: 1.0),
        ],
        translator);
    await wait(tester, 4.5);
    await tester.tap(find.byTooltip('Show Partner'));
    await wait(tester, 0.6);
    expect(onPartner(find.text('价格是200元。')), findsOneWidget);
    expect(onPartner(find.text(first)), findsOneWidget);

    // The second sentence is final at 8.0 s and its translation takes 1.5 s: the view is on it, not on the first.
    await wait(tester, 3.5);
    expect(translator.requestsFor(second), 1);
    expect(onPartner(find.text(second)), findsOneWidget);
    expect(onPartner(find.text('…')), findsOneWidget);
    expect(onPartner(find.textContaining('200')), findsNothing,
        reason: 'the earlier figure is not shown as the newest');
    expect(onPartner(find.textContaining('not translated')), findsNothing);

    // Both tries fail: the view says so, in both languages, and still shows what was said.
    await wait(tester, 3.4);
    expect(translator.requestsFor(second), 2);
    expect(onPartner(find.text(second)), findsOneWidget);
    expect(onPartner(find.text('未能翻译 · not translated')), findsOneWidget);
    expect(onPartner(find.textContaining('200')), findsNothing);

    // A card of two sentences, the second without translation: the first one's translation, with the same line.
    await wait(tester, 8);
    expect(translator.requestsFor(fourth), 2);
    expect(onPartner(find.text('我们星期一发货。')), findsOneWidget);
    expect(onPartner(find.text('$third $fourth')), findsOneWidget);
    expect(onPartner(find.text('未能翻译 · not translated')), findsOneWidget);

    await tester.pageBack();
    await wait(tester, 0.6);
    await stopCall(tester);
  });

  testWidgets('a translation cut in mid-sentence keeps its mark on Show Partner when its voice then fails',
      (tester) async {
    const english = 'I cannot come tomorrow, but the day after works.';
    final translator = FakeTranslator()
      ..pieces[english] = ['我明天不能来，', '但是后', '天可以。']
      ..breakAfterPieces[english] = 2;
    final voice = FakeVoice()..failing.addAll(['我明天不能来，', '我明天不能来，但是后']);
    final controller = await startCall(tester, [Utterance(english, at: 1.0, seconds: 2.0)], translator, voice: voice);
    await wait(tester, 7);
    final s = controller.session!.book.turns.single.sentences.single;
    expect((s.translation, s.reason), ('我明天不能来，但是后', 'voice_error'));
    await tester.tap(find.byTooltip('Show Partner'));
    await wait(tester, 0.6);
    expect(onPartner(find.text('我明天不能来，但是后')), findsOneWidget);
    expect(onPartner(find.text('译文不完整 · translation cut')), findsOneWidget, reason: 'in Chinese for the partner');

    await tester.pageBack();
    await wait(tester, 0.6);
    await stopCall(tester);
  });

  testWidgets('a translation whose figures agree has no mark on Show Partner', (tester) async {
    await startCall(
        tester,
        [Utterance('The price is 15 yuan.', at: 1.0, seconds: 1.5)],
        FakeTranslator(answers: {'The price is 15 yuan.': '价格是15元。'}));
    await wait(tester, 5);
    await tester.tap(find.byTooltip('Show Partner'));
    await wait(tester, 0.6);
    expect(onPartner(find.text('价格是15元。')), findsOneWidget);
    expect(onPartner(find.textContaining('Figures differ')), findsNothing);

    await tester.pageBack();
    await wait(tester, 0.6);
    await stopCall(tester);
  });

  // The navigation bar of a phone (48 px), and none (0, as on Windows: the end where it was before, at 4c68341).
  for (final (inset, bottom) in [(0.0, 756.0), (48.0, 780.0 - 48)]) {
    testWidgets('a long translation on Show Partner scrolls to its end above a navigation bar of $inset px',
        (tester) async {
      const english = 'We need forty-eight boxes delivered to the warehouse before Friday.';
      await startCall(tester, [Utterance(english, at: 1.0, seconds: 2.0)],
          FakeTranslator(answers: {english: '我们需要在星期五之前把四十八箱送到仓库。' * 8}));
      phone(tester, inset);
      await wait(tester, 5);
      await tester.tap(find.byTooltip('Show Partner'));
      await wait(tester, 0.6);
      final end = await bottomAtEnd(tester, find.byType(PartnerView), onPartner(find.text(english)));
      expect(tester.takeException(), isNull);
      expect(end, inset == 0 ? bottom : lessThanOrEqualTo(bottom));
      await tester.pageBack();
      await wait(tester, 0.6);
      await stopCall(tester);
    });
  }
}
