import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/figures.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/turns.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/ui/app.dart';
import 'package:live_translator_2/ui/controller.dart';
import 'package:live_translator_2/ui/live_view.dart';
import 'package:live_translator_2/ui/partner_view.dart';
import 'package:live_translator_2/ui/theme.dart';
import 'package:live_translator_2/ui/transcript_views.dart';

import 'app_smoke_test.dart' show wait;
import 'fakes/harness.dart' show FakeMic, FakeRecognizer, FakeTranslator, FakeVoice, MemoryJournal, Utterance;
import 'part1_ui_skins_test.dart' show controllerFor, keyed, press;
import 'partner_view_test.dart' show startCall;

const speakers = TranscriptViewMode.speakers;
const bubbles = TranscriptViewMode.bubbles;
const split = TranscriptViewMode.faceToFace;
const modes = [
  (speakers, 'speakers', 'Speakers', 'Speakers (heard + translation, live)', Icons.grid_view),
  (bubbles, 'bubbles', 'Bubbles', 'Chat Bubbles', Icons.chat_bubble_outline),
  (split, 'face_to_face', 'Split', 'Face-to-Face Split', Icons.splitscreen),
];

void screen(WidgetTester tester, Size size, {double scale = 1}) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
}

Session fixture(AppController c) => c.session = Session(clock: c.clock, mic: FakeMic(), recognizer: FakeRecognizer([]),
    translator: FakeTranslator(), voice: FakeVoice(), sink: c.mixer, journal: MemoryJournal());

Sentence add(TurnBook book, Lang lang, String heard, String? translation, {SentenceState? state}) {
  final start = (book.turns.lastOrNull?.endSample ?? 0) + 1600;
  final s = Sentence(id: book.nextSentenceId(), lang: lang, heard: heard, startSample: start,
      endSample: start + 16000, speechEndMs: 0)
    ..translation = translation
    ..state = state ?? (translation == null ? SentenceState.translating : SentenceState.played);
  book.place(s);
  return s;
}

void markedTurns(TurnBook book) {
  add(book, Lang.en, 'Pay 15 yuan.', '请付50元。', state: SentenceState.textOnly)
    ..figures = checkFigures('Pay 15 yuan.', '请付50元。')
    ..translationBroken = true;
  add(book, Lang.en, 'Keep the receipt.', null, state: SentenceState.notTranslated);
  add(book, Lang.zh, '要12箱。', 'We need 12 boxes.').reheard = true;
}

Finder inside(Finder area, Finder child) => find.descendant(of: area, matching: child);
Finder get menu => keyed('view-mode-menu-btn');
Finder get sidebar => keyed('sidebar-view-mode-segmented');
Finder get partner => find.byType(PartnerView);

void expectExcludedActionsAbsent() {
  for (final label in ['Captions', 'Live Subtitles', 'Copy turn', 'Verify Price', 'Copy Read-Back',
    'Amount matched', 'Replay']) {
    expect(find.text(label), findsNothing, reason: label);
    expect(find.byTooltip(label), findsNothing, reason: label);
  }
  expect(find.byIcon(Icons.copy), findsNothing);
  expect(find.byIcon(Icons.play_arrow), findsNothing);
}

void expectMarks(Finder area, List<String> labels) {
  final tags = inside(area, find.byType(Tag));
  expect(tags, findsNWidgets(labels.length));
  for (final label in labels) {
    expect(inside(tags, find.text(label)), findsOneWidget, reason: label);
  }
}

Future<void> showView(WidgetTester tester, Widget view) =>
    tester.pumpWidget(MaterialApp(home: Scaffold(body: view)));

void main() {
  test('the three layouts retain their v1 labels and use stable settings IDs', () {
    expect(TranscriptViewMode.values, [speakers, bubbles, split]);
    expect(const AppSettings().transcriptViewMode, isNull);
    expect(AppSettings.fromJson({}).transcriptViewMode, isNull);
    for (final (mode, id, shortLabel, label, _) in modes) {
      expect((mode.id, mode.shortLabel, mode.label), (id, shortLabel, label));
      final saved = const AppSettings(earSplit: EarSplit.both).copyWith(transcriptViewMode: mode).toJson();
      expect(saved['transcript_view_mode'], id);
      final restored = AppSettings.fromJson(saved).copyWith(engine: EngineChoice.offlineDemo);
      expect((restored.transcriptViewMode, restored.earSplit), (mode, EarSplit.both));
    }
    for (final (raw, expected) in [
      (' BUBBLES ', bubbles), ('FACE_TO_FACE', split), ('faceToFace', split),
      ('speakers', null), ('subtitles', speakers), ('Captions', speakers), ('something else', speakers),
      (null, null),
    ]) {
      expect(AppSettings.fromJson({'transcript_view_mode': raw}).transcriptViewMode, expected);
    }
  });

  for (final wide in [false, true]) {
    testWidgets('selecting a layout persists idle and keeps the live recognizer and turn (wide: $wide)',
        (tester) async {
      screen(tester, wide ? const Size(1280, 800) : const Size(360, 640));
      final mic = FakeMic();
      final c = controllerFor(tester, microphone: mic);
      c.saveKey('sk-fake-key-for-tests');
      await tester.pumpWidget(LiveTranslatorApp(controller: c));
      expect(tester.getCenter(keyed('open-history-btn')).dx, lessThan(tester.getCenter(menu).dx));
      expect(tester.getCenter(menu).dx, lessThan(tester.getCenter(keyed('skin-picker-btn')).dx));
      expect(inside(menu, find.byIcon(wide ? Icons.grid_view : Icons.chat_bubble_outline)), findsOneWidget);
      if (wide) {
        expect(tester.getCenter(keyed('sidebar-direction-segmented')).dy, lessThan(tester.getCenter(sidebar).dy));
        expect(tester.getCenter(sidebar).dy, lessThan(tester.getCenter(keyed('sidebar-appearance-card')).dy));
      }
      Future<void> pick(TranscriptViewMode mode) async {
        final (_, id, shortLabel, label, icon) = modes.singleWhere((m) => m.$1 == mode);
        if (wide) {
          await press(tester, inside(sidebar, find.text(shortLabel)));
          expect(tester.widget<SegmentedButton<TranscriptViewMode>>(sidebar).selected, {mode});
        } else {
          await press(tester, menu);
          final items = find.byType(PopupMenuItem<TranscriptViewMode>);
          expect(items, findsNWidgets(3));
          for (final (m, _, _, title, glyph) in modes) {
            final item = find.widgetWithText(PopupMenuItem<TranscriptViewMode>, title);
            expect(inside(item, find.byIcon(glyph)), findsOneWidget);
            final check = inside(item, find.byIcon(Icons.check));
            final selected = c.settings.transcriptViewMode ?? bubbles;
            expect(check, m == selected ? findsOneWidget : findsNothing);
            if (m == selected) {
              expect(tester.widget<Icon>(check).color, AppTheme.of(tester.element(menu)).accentPrimary);
            }
          }
          expectExcludedActionsAbsent();
          await press(tester, inside(items, find.text(label)));
        }
        expect(inside(menu, find.byIcon(icon)), findsOneWidget);
        expect(c.paths.settings.path, endsWith('settings.local.json'));
        expect(SettingsStore(c.paths.settings).load().transcriptViewMode?.id, id);
      }

      await pick(bubbles);
      expect(keyed('bubbles-view'), findsOneWidget);
      await press(tester, keyed('start-stop'));
      try {
        await wait(tester, 4);
        final session = c.session!;
        final recognizer = session.recognizer as FakeRecognizer;
        final turn = session.book.turns.single;
        for (final mode in [split, speakers, bubbles]) {
          await pick(mode);
          expect(find.text('早上好。'), findsOneWidget);
          expect(c.session, same(session));
          expect(session.book.turns.single, same(turn));
          expect((session.running, session.reconnects, recognizer.connectCalls, mic.starts, mic.stops),
              (true, 0, 1, 1, 0));
        }
      } finally {
        final stopped = c.stop();
        await wait(tester, 5);
        await stopped;
        await tester.pump(const Duration(seconds: 15));
      }
    });
  }

  testWidgets('the sidebar shows a write error and keeps the last saved layout until retry succeeds', (tester) async {
    screen(tester, const Size(1280, 800));
    var full = true;
    final c = controllerFor(tester, ops: FileOps(pause: (_) {}, beforeAttempt: (_) {
      if (full) throw StateError('disk full (fake)');
    }));
    await tester.pumpWidget(LiveTranslatorApp(controller: c));
    await press(tester, inside(sidebar, find.text('Split')));
    expect(find.textContaining('disk full'), findsOneWidget);
    expect(tester.widget<SegmentedButton<TranscriptViewMode>>(sidebar).selected, {speakers});
    expect(find.byType(SpeakersView), findsOneWidget);
    full = false;
    await press(tester, inside(sidebar, find.text('Split')));
    expect(find.textContaining('disk full'), findsNothing);
    expect(keyed('split-view'), findsOneWidget);
    expect(c.settingsStore.load().transcriptViewMode, split);
  });

  testWidgets('empty bubbles show readiness, listening and the selected direction', (tester) async {
    await showView(tester, const BubblesView(session: null));
    expect(find.text('Ready to Translate (EN ↔ 中文)'), findsOneWidget);
    expect(find.textContaining('Paused'), findsNothing);
    final s = fixture(controllerFor(tester))..status = SessionStatus.running;
    for (final (filter, hint) in [
      (DirectionFilter.you, 'Paused (You only)'),
      (DirectionFilter.them, 'Paused (Them only)'),
    ]) {
      await showView(tester, BubblesView(session: s, directionFilter: filter));
      expect(find.text('Listening (EN ↔ 中文)'), findsOneWidget);
      expect(find.text(hint), findsOneWidget);
    }
  });

  testWidgets('bubbles align by speaker, newest at the bottom, with the journal marks on their own turn',
      (tester) async {
    final s = fixture(controllerFor(tester));
    markedTurns(s.book);
    await showView(tester, BubblesView(session: s, fontScale: 1.32));
    final en = keyed('bubble-t1'), zh = keyed('bubble-t2');
    expect(tester.widget<Align>(en).alignment, Alignment.centerRight);
    expect(tester.widget<Align>(zh).alignment, Alignment.centerLeft);
    final decoration = tester.widget<Container>(inside(en, find.byType(Container)).first).decoration! as BoxDecoration;
    expect((decoration.border! as Border).top, BorderSide(color: AppTheme.of(tester.element(en)).accentDanger,
        width: 1.5));
    final you = inside(en, find.text('You · 中文')), them = inside(zh, find.text('Them · English'));
    expect(tester.getCenter(you).dx, greaterThan(tester.getCenter(them).dx));
    expect(tester.getCenter(you).dy, lessThan(tester.getCenter(them).dy));
    expect(inside(en, find.text('Pay 15 yuan. Keep the receipt.')), findsOneWidget);
    expect(inside(zh, find.text('要12箱。')), findsOneWidget);
    final translation = tester.widget<Text>(inside(en, find.text('请付50元。')));
    expect(translation.style!.fontSize, closeTo(18 * 1.32, 0.001));
    expect(translation.style!.fontWeight, FontWeight.w600);
    expect(inside(zh, find.text('We need 12 boxes.')), findsOneWidget);
    expectMarks(en, ['text only', 'not translated', 'translation cut', 'Figures differ']);
    expectMarks(zh, ['figures pending', 're-heard']);
    expect(find.text('Show'), findsNWidgets(2));
    expectExcludedActionsAbsent();
    final history = tester.widget<ListView>(inside(keyed('bubbles-view'), find.byType(ListView)));
    expect(history.reverse, isTrue);
    expect(history.childrenDelegate, isA<SliverChildBuilderDelegate>());
  });

  testWidgets('new partials get their own bubble and joined partials extend only the newest heard text',
      (tester) async {
    final s = fixture(controllerFor(tester));
    Future<void> draw() => showView(tester, BubblesView(session: s));
    s.book.setPartial('Hello', startSample: 0);
    await draw();
    expect(find.text('You · 中文'), findsOneWidget);
    expect(tester.widget<Align>(keyed('bubble-partial')).alignment, Alignment.centerRight);
    expect(tester.widget<Text>(find.text('Hello')).style!.fontStyle, FontStyle.italic);
    expect(find.text('Show'), findsNothing);
    add(s.book, Lang.en, 'Hello.', null);
    s.book.setPartial('again', startSample: 18000);
    await draw();
    final first = keyed('bubble-t1');
    final joined = tester.widget<Text>(inside(first, find.text('Hello. again'))).textSpan! as TextSpan;
    expect(joined.children!.last.style!.fontStyle, FontStyle.italic);
    expect(find.text('You · 中文'), findsOneWidget);
    expect(inside(first, find.text('translating...')), findsOneWidget);
    s.book.setPartial('after a pause', startSample: 90000);
    await draw();
    expect(find.text('You · 中文'), findsNWidgets(2));
    expect(inside(first, find.text('Hello.')), findsOneWidget);
    expect(inside(first, find.text('after a pause')), findsNothing);
    s.book.setPartial('明天', startSample: 92000);
    await draw();
    expect(find.text('Them · English'), findsOneWidget);
    expect(tester.widget<Align>(keyed('bubble-partial')).alignment, Alignment.centerLeft);
    expect(tester.widget<Text>(find.text('明天')).style!.fontStyle, FontStyle.italic);
    expect(tester.getCenter(find.text('明天')).dy, greaterThan(tester.getCenter(find.text('Hello.')).dy));
    add(s.book, Lang.zh, '明天', 'Tomorrow');
    s.book.setPartial('再见', startSample: 36000);
    await draw();
    expect(inside(keyed('bubble-t2'), find.text('明天再见')), findsOneWidget);
  });

  testWidgets('a long conversation opens on the newest bubble and builds earlier turns on scroll', (tester) async {
    screen(tester, const Size(360, 640));
    final s = fixture(controllerFor(tester));
    for (var i = 1; i <= 50; i++) {
      if (i.isOdd) {
        add(s.book, Lang.en, 'Question $i', '问题$i');
      } else {
        add(s.book, Lang.zh, '回答$i', 'Reply $i');
      }
    }
    await showView(tester, BubblesView(session: s));
    expect(inside(keyed('bubble-t50'), find.text('Reply 50')), findsOneWidget);
    expect(keyed('bubble-t1'), findsNothing);
    await tester.scrollUntilVisible(keyed('bubble-t1'), 500,
        scrollable: inside(keyed('bubbles-view'), find.byType(Scrollable)));
    expect(inside(keyed('bubble-t1'), find.text('Question 1')), findsOneWidget);
  });

  testWidgets('Split rotates the Chinese half and shows only the latest turn in each direction', (tester) async {
    screen(tester, const Size(600, 600));
    final s = fixture(controllerFor(tester));
    final top = keyed('split-partner-half'), bottom = keyed('split-you-half');
    Future<void> draw([DirectionFilter direction = DirectionFilter.both]) =>
        showView(tester, SplitView(session: s, directionFilter: direction));
    await draw(DirectionFilter.them);
    final rotation = tester.widget<Transform>(top).transform;
    expect(rotation.entry(0, 0), closeTo(-1, 1e-10));
    expect(rotation.entry(1, 1), closeTo(-1, 1e-10));
    expect(rotation.entry(0, 1), closeTo(0, 1e-10));
    expect(inside(top, find.text('对方 · 中文翻译')), findsOneWidget);
    expect(inside(top, find.text('Ready to Translate')), findsOneWidget);
    expect(inside(top, find.text('Paused (Them only)')), findsOneWidget);
    expect(inside(bottom, find.text('You · English Translation')), findsOneWidget);
    expect(inside(bottom, find.text('Ready to Translate')), findsOneWidget);
    expect(inside(bottom, find.textContaining('Paused')), findsNothing);
    s.book.setPartial('先看看', startSample: 0);
    await draw();
    expect(inside(bottom, find.text('先看看')), findsOneWidget);
    expect(inside(bottom, find.text('Ready to Translate')), findsNothing);
    add(s.book, Lang.en, 'Old turn.', '旧的。');
    add(s.book, Lang.zh, '早上好。', 'Morning.');
    markedTurns(s.book);
    s.book.setPartial('请快点。', startSample: s.book.turns.last.endSample);
    await draw(DirectionFilter.you);
    expect(find.text('旧的。'), findsNothing);
    expect(find.text('Morning.'), findsNothing);
    expect(inside(top, find.text('请付50元。')), findsOneWidget);
    expect(inside(top, find.text('Pay 15 yuan. Keep the receipt.')), findsOneWidget);
    expect(inside(bottom, find.text('We need 12 boxes.')), findsOneWidget);
    final translated = tester.widget<Text>(inside(bottom, find.text('We need 12 boxes.')));
    expect((translated.style!.fontSize, translated.style!.fontWeight), (24, FontWeight.w700));
    final joined = tester.widget<Text>(inside(bottom, find.text('要12箱。请快点。'))).textSpan! as TextSpan;
    expect(joined.children!.last.style!.fontStyle, FontStyle.italic);
    expect(tester.getCenter(find.text('You · English Translation')).dy,
        lessThan(tester.getCenter(find.text('We need 12 boxes.')).dy));
    expect(inside(bottom, find.text('Paused (You only)')), findsOneWidget);
    expect(inside(top, find.textContaining('Paused')), findsNothing);
    expectMarks(top, ['text only', 'not translated', 'translation cut']);
    expect(inside(top, find.text('数字可能有误 · Figures differ')), findsOneWidget);
    expect(inside(bottom, find.text('数字可能有误 · Figures differ')), findsNothing);
    expectMarks(bottom, ['figures pending', 're-heard']);
    s.book.setPartial('Next question', startSample: 120000);
    await draw();
    final next = tester.widget<Text>(inside(top, find.text('Next question')));
    expect(next.style!.fontStyle, FontStyle.italic);
    expect(inside(top, find.text('请付50元。')), findsOneWidget);
    expectExcludedActionsAbsent();
  });

  testWidgets('a 60-word Split card keeps its not translated mark visible while the text scrolls', (tester) async {
    screen(tester, const Size(360, 640));
    final s = fixture(controllerFor(tester));
    final heard = List.filled(60, 'untranslated').join(' ');
    add(s.book, Lang.zh, heard, null, state: SentenceState.notTranslated);
    await showView(tester, SplitView(session: s));
    final half = keyed('split-you-half'), tag = inside(half, find.text('not translated'));
    final scroll = inside(half, find.byType(SingleChildScrollView));
    final rect = tester.getRect(tag);
    expect(tester.getRect(half).contains(rect.center), isTrue);
    expect(rect.bottom, lessThanOrEqualTo(tester.getRect(scroll).top));
    final position = tester.state<ScrollableState>(inside(scroll, find.byType(Scrollable))).position;
    expect(position.maxScrollExtent, greaterThan(0));
    position.jumpTo(position.maxScrollExtent);
    await tester.pump();
    expect(tester.getRect(tag), rect);
  });

  testWidgets('both phone Split panes follow a growing turn, keep warnings visible and scroll back to its opening',
      (tester) async {
    final c = await startCall(tester, [], FakeTranslator());
    try {
      screen(tester, const Size(360, 640));
      expect(c.setTranscriptViewMode(split), isNull);
      await wait(tester, 0.5);
      final session = c.session!;
      expect(session.running, isTrue);
      Future<void> update() async {
        session.changed();
        await tester.pump();
      }

      for (final (lang, half, heading, empty, partial, sentences) in [
        (Lang.en, keyed('split-partner-half'), '对方 · 中文翻译', 'Listening…', 'Nearly ready.', const [
          ('Hello.', '你好。'),
          ('Pay 15 yuan.', '请先向入口处的工作人员交50元定金，再把收据和入场券放在一起。'),
          ('Cross the bridge.', '沿着河边的小路往前走，过桥以后在路口等其他人一起到达。'),
          ('Ask at the desk.', '如果到了门口还是没有看见我们，可以请前台帮忙打听一下消息。'),
          ('Wait here.', '我们会在天黑以前回到这里，请留在大厅靠近窗户的那张长椅旁边。'),
        ]),
        (Lang.zh, keyed('split-you-half'), 'You · English Translation', 'Listening…', '可以了。', const [
          ('早安。', 'Morning.'),
          ('押金15元。', 'Leave a deposit of 50 yuan at the counter and ask the clerk for a receipt.'),
          ('从侧门进。', 'Take the side entrance and follow the wall until you reach the red sign.'),
          ('找门卫。', 'Show the receipt to the guard waiting near the stairs and ask him for directions.'),
          ('晚些再来。', 'Come back once the doors open and meet the rest of us by the window.'),
        ]),
      ]) {
        final scroll = inside(half, find.byType(SingleChildScrollView));
        final direction = lang == Lang.en ? -1.0 : 1.0; // The partner reads the top half upside down.
        expect(tester.getTopLeft(inside(half, find.text(empty))).dy, closeTo(tester.getTopLeft(scroll).dy, 0.01));
        session.book.partial = null;
        final (firstHeard, opening) = sentences.first;
        add(session.book, lang, firstHeard, opening);
        await update();
        final firstLine = tester.getTopLeft(inside(half, find.text(opening))).dy;
        expect(firstLine, closeTo(tester.getTopLeft(scroll).dy, 0.01));
        final headingEnd = tester.getBottomLeft(inside(half, find.text(heading))).dy;
        final banner = inside(half, find.text('数字可能有误 · Figures differ'));
        final bannerHeight = banner.evaluate().isEmpty ? 0 : tester.getSize(banner).height;
        expect((firstLine - headingEnd) * direction, inInclusiveRange(0, 30 + bannerHeight));

        // add() leaves 100 ms between sentences, so all five extend the same card.
        for (final (heard, translation) in sentences.skip(1)) {
          add(session.book, lang, heard, translation).figures = checkFigures(heard, translation);
          await update();
        }
        final turn = session.book.turns.last;
        expect(turn.sentences, hasLength(5));
        session.book.setPartial(partial, startSample: turn.endSample);
        await update();

        final clip = tester.getRect(scroll).inflate(0.01);
        bool wordsVisible(String fragment) {
          final text = inside(half, find.textContaining(fragment, findRichText: true));
          final paragraph = tester.renderObject<RenderParagraph>(text);
          final start = paragraph.text.toPlainText().indexOf(fragment);
          final selection = TextSelection(baseOffset: start, extentOffset: start + fragment.length);
          final boxes = paragraph.getBoxesForSelection(selection);
          return boxes.isNotEmpty && boxes.every((box) {
            final rect = box.toRect();
            return clip.contains(paragraph.localToGlobal(rect.topLeft)) &&
                clip.contains(paragraph.localToGlobal(rect.bottomRight));
          });
        }
        for (final words in [lang == Lang.en ? '长椅旁边。' : 'the window.', sentences.last.$1, partial]) {
          expect(wordsVisible(words), isTrue, reason: '$words should be visible before any drag');
        }
        expect(wordsVisible(opening), isFalse);
        expect(tester.widget<SingleChildScrollView>(scroll).reverse, isTrue);
        final warning = inside(half, find.text('数字可能有误 · Figures differ'));
        final warningRect = tester.getRect(warning);
        expect(tester.getRect(half).contains(warningRect.center), isTrue);
        expect(clip.overlaps(warningRect), isFalse);

        final position = tester.state<ScrollableState>(inside(scroll, find.byType(Scrollable))).position;
        await tester.drag(scroll, Offset(0, direction * (position.maxScrollExtent + 64)));
        await tester.pumpAndSettle();
        expect(wordsVisible(opening), isTrue);
        expect(wordsVisible(partial), isFalse);
        expect(tester.getRect(warning), warningRect);
      }
    } finally {
      final stopped = c.stop();
      await wait(tester, 5);
      await stopped;
      await tester.pump(const Duration(seconds: 15));
    }
  });

  testWidgets('Show opens the chosen turn in either language and the toolbar follows the latest English turn',
      (tester) async {
    screen(tester, const Size(1280, 800));
    final c = controllerFor(tester);
    final book = fixture(c).book;
    add(book, Lang.en, 'First.', '第一句。');
    add(book, Lang.zh, '有20个。', 'There are 30.').figures = checkFigures('有20个。', 'There are 30.');
    add(book, Lang.en, 'Last.', '最后一句。');
    c.setTranscriptViewMode(bubbles);
    await tester.pumpWidget(LiveTranslatorApp(controller: c));
    Future<void> open(Finder button, String source, String translation) async {
      await press(tester, button);
      expect(inside(partner, find.text(source)), findsOneWidget);
      expect(inside(partner, find.text(translation)), findsOneWidget);
      if (source == '有20个。') expect(inside(partner, find.textContaining('Figures differ')), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
    }
    await open(keyed('show-partner-t1'), 'First.', '第一句。');
    await open(keyed('show-partner-t2'), '有20个。', 'There are 30.');
    await press(tester, inside(sidebar, find.text('Split')));
    await open(inside(keyed('split-partner-half'), keyed('show-partner-t3')), 'Last.', '最后一句。');
    await open(inside(keyed('split-you-half'), keyed('show-partner-t2')), '有20个。', 'There are 30.');
    await open(find.byTooltip('Show Partner'), 'Last.', '最后一句。');
    await showView(tester, PartnerView(controller: c, turnId: 'evicted'));
    expect(inside(partner, find.text('最后一句。')), findsOneWidget);
  });

  testWidgets('a locked turn stays on screen as new turns arrive, with the warning saved in its journal',
      (tester) async {
    const quote = '一共15元。', translated = 'The total is 50 yuan.';
    const question = 'Where should we meet?', reply = '车站门口见。';
    final c = await startCall(tester, [
      Utterance(quote, at: 1, seconds: 1), Utterance(question, at: 6, seconds: 1),
      Utterance(reply, at: 10, seconds: 1),
    ], FakeTranslator(answers: {quote: translated, question: '在哪里见面？', reply: 'Meet at the station.'}),
        voice: FakeVoice()..failing.add(translated));
    try {
      c.setTranscriptViewMode(bubbles);
      await wait(tester, 5);
      expectMarks(keyed('bubble-t1'), ['text only', 'Figures differ']);
      await press(tester, keyed('show-partner-t1'));
      await press(tester, keyed('partner-lock-btn'));
      await wait(tester, 8);
      expect(c.session!.book.turns, hasLength(3));
      expect(inside(partner, find.text(quote)), findsOneWidget);
      expect(inside(partner, find.text(translated)), findsOneWidget);
      expect(inside(partner, find.textContaining('Figures differ')), findsOneWidget);
      expect(inside(partner, find.text('Meet at the station.')), findsNothing);
      await tester.pageBack();
      await wait(tester, 0.5);
    } finally {
      final stopped = c.stop();
      await wait(tester, 5);
      await stopped;
      await tester.pump(const Duration(seconds: 15));
    }
    final sentence = c.loadCall(c.session!.journal.callId)!.sentences.first;
    expect((sentence['heard_text'], sentence['state'], figureMark(sentence)), (quote, 'text_only', 'Figures differ'));
  });

  for (final (width, height, scale) in [(360, 640, 1.0), (360, 640, 2.0), (320, 568, 2.0), (1280, 800, 1.0)]) {
    testWidgets('all three layouts and their menu fit ${width}x$height with ${scale}x system text', (tester) async {
      screen(tester, Size(width.toDouble(), height.toDouble()), scale: scale);
      final c = controllerFor(tester);
      final book = fixture(c).book;
      markedTurns(book);
      c.setTranscriptFontScale(TranscriptFontScale.theatre);
      c.setDirectionFilter(DirectionFilter.you);
      await tester.pumpWidget(LiveTranslatorApp(controller: c));
      for (final (mode, _, _, label, _) in modes) {
        await press(tester, menu);
        expect(tester.takeException(), isNull, reason: label);
        await press(tester, find.text(label));
        final layout = switch (mode) {
          speakers => find.byType(SpeakersView),
          bubbles => keyed('bubbles-view'),
          split => keyed('split-view'),
        };
        expect(layout, findsOneWidget);
        expect(tester.takeException(), isNull, reason: label);
        if (mode == split && scale == 2.0) {
          final translation = inside(keyed('split-you-half'), find.text('We need 12 boxes.'));
          expect(tester.widget<Text>(translation).style!.fontSize, closeTo(20 * 1.32, 0.001));
        }
        if (mode == split && width == 320) {
          final scroll = inside(layout, find.byType(Scrollable)).first;
          final position = tester.state<ScrollableState>(scroll).position;
          expect(position.maxScrollExtent, greaterThan(0));
          position.jumpTo(position.maxScrollExtent);
          await tester.pump();
          await tester.ensureVisible(keyed('show-partner-t2'));
          expect(keyed('show-partner-t2').hitTestable(), findsOneWidget);
        }
      }
    });
  }
}
