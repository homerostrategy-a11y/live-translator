import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/config/paths.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/ui/app.dart';
import 'package:live_translator_2/ui/appearance_sheet.dart';
import 'package:live_translator_2/ui/controller.dart';
import 'package:live_translator_2/ui/history_view.dart';
import 'package:live_translator_2/ui/partner_view.dart';
import 'package:live_translator_2/ui/settings_view.dart';
import 'package:live_translator_2/ui/theme.dart';

import 'app_smoke_test.dart' show bottomAtEnd, wait;
import 'call_state_widget_test.dart' show TesterClock;
import 'fakes/harness.dart' show FakeAudio, FakeMic, FakeRecognizer, FakeTranslator, FakeVoice, Utterance;

Finder keyed(String name) => find.byKey(ValueKey(name));

AppController controllerFor(WidgetTester tester, {FileOps? ops, FakeMic? microphone}) {
  final dir = Directory.systemTemp.createTempSync('lt2_skin_test_');
  addTearDown(() => dir.deleteSync(recursive: true));
  final clock = TesterClock(tester);
  return AppController(
    paths: AppPaths.inFolder(dir, Directory(joinPath(dir.path, 'demo-journals'))),
    clock: clock, backend: FakeAudio(clock), windows: true, ops: ops,
    mic: (_) => microphone ?? FakeMic(),
    stages: (_, _) => (
      recognizer: FakeRecognizer([Utterance('Good morning.', at: 1, seconds: 1)]),
      translator: FakeTranslator(answers: {'Good morning.': '早上好。'}), voice: FakeVoice(),
      prices: const StagePrices(), setup: const {'endpoint_host': 'fake'}, close: () {},
    ),
  );
}

void display(WidgetTester tester, {bool wide = false, double scale = 1.0}) {
  tester.view.physicalSize = wide ? const Size(1100, 800) : const Size(360, 780);
  tester.view.devicePixelRatio = 1;
  tester.view.padding = tester.view.viewPadding = FakeViewPadding(bottom: wide ? 0 : 48);
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
}

void expectExcludedControlsAbsent() {
  for (final label in [
    'Captions', 'Live Subtitles', 'Verify Price', 'Copy AI Notice', 'Mic Boost', 'Translated Volume',
    'End-of-Speech Pause', 'Copy turn', 'Amount matched',
    'Gemini 4 Live Translate', 'OpenRouter', 'My Enrolled Qwen Voice', 'Speaker (Auto Echo-Guard)',
  ]) {
    expect(find.text(label), findsNothing, reason: label);
  }
  expect(keyed('language-pair-pill'), findsNothing, reason: 'the v1 language picker is absent');
}

Future<void> press(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pump();
  await wait(tester, 0.5);
}

void main() {
  test('the six v1 palettes and four transcript scales retain their order, metadata and defaults', () {
    const skins = [
      ('obsidian_studio', 'Obsidian Studio', 'DARK', Brightness.dark, false, false, 0xFF0B0F17, 14.0),
      ('odysseus_ivory', 'Odysseus Ivory', 'WARM LIGHT', Brightness.light, false, true, 0xFFF6F1E7, 12.0),
      ('shenzhen_jade', 'Ink & Jade', 'DARK', Brightness.dark, false, false, 0xFF091110, 15.0),
      ('amoled_midnight', 'Midnight OLED', 'TRUE OLED', Brightness.dark, true, false, 0xFF000000, 16.0),
      ('nordic_daylight', 'Nordic Daylight', 'LIGHT', Brightness.light, false, false, 0xFFF1F5F9, 12.0),
      ('imperial_lounge', 'Velvet & Gold', 'LUXE DARK', Brightness.dark, false, true, 0xFF110D14, 16.0),
    ];
    expect(AppSkinId.values, hasLength(6));
    for (final (i, id) in AppSkinId.values.indexed) {
      final p = AppTheme.paletteFor(id);
      expect((id.id, id.title, id.modeBadge, p.brightness, p.isTrueOled, p.useEditorialSerif, p.bg.toARGB32(),
          p.cardRadius), skins[i]);
      expect(AppSkinIdMeta.fromId(' ${id.id.toUpperCase()} '), id);
      expect(AppSkinIdMeta.fromId(id.name), id);
      final theme = AppTheme.themeFor(id);
      expect(theme.extension<AppSkinPalette>(), p);
      expect(theme.brightness, skins[i].$4);
      expect(theme.appBarTheme.systemOverlayStyle!.systemNavigationBarColor, p.surface);
    }
    expect(TranscriptFontScale.values.map((s) => (s.id, s.label, s.factor)), [
      ('compact', 'Compact', 0.90), ('standard', 'Default', 1.00),
      ('large', 'Large', 1.16), ('theatre', 'Theatre', 1.32),
    ]);
    for (final s in TranscriptFontScale.values) {
      expect(TranscriptFontScaleMeta.fromId(' ${s.id.toUpperCase()} '), s);
    }
    expect(AppSkinIdMeta.fromId('gone'), AppSkinId.obsidianStudio);
    expect(TranscriptFontScaleMeta.fromId(null), TranscriptFontScale.standard);
  });

  test('settings preserve appearance, other preferences and old or damaged files', () {
    final dir = Directory.systemTemp.createTempSync('lt2_skin_store_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File(joinPath(dir.path, 'fixture.json'));
    final store = SettingsStore(file);
    void defaults() {
      final s = store.load();
      expect((s.appSkin, s.transcriptFontScale), (AppSkinId.obsidianStudio, TranscriptFontScale.standard));
    }
    defaults();
    for (final data in ['{"ear_split":"both"}', '{"app_skin":2,"transcript_font_scale":[]}', '[]', '{broken']) {
      file.writeAsStringSync(data);
      defaults();
      expect(file.readAsStringSync(), data);
    }
    store.save(const AppSettings(earSplit: EarSplit.both, saveSourceAudio: false)
        .copyWith(appSkin: AppSkinId.odysseusIvory, transcriptFontScale: TranscriptFontScale.theatre));
    final json = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
    expect([json['app_skin'], json['transcript_font_scale']], ['odysseus_ivory', 'theatre']);
    final s = store.load().copyWith(engine: EngineChoice.offlineDemo);
    expect((s.appSkin, s.transcriptFontScale, s.earSplit, s.saveSourceAudio),
        (AppSkinId.odysseusIvory, TranscriptFontScale.theatre, EarSplit.both, false));
  });

  testWidgets('a failed appearance write returns its error and keeps the last saved appearance', (tester) async {
    var full = false;
    final c = controllerFor(tester, ops: FileOps(pause: (_) {}, beforeAttempt: (_) {
      if (full) throw const FileSystemException('disk full (fake)');
    }));
    expect(c.setTranscriptFontScale(TranscriptFontScale.large), isNull);
    full = true;
    expect(c.setAppSkin(AppSkinId.imperialLounge), contains('disk full'));
    expect(c.setTranscriptFontScale(TranscriptFontScale.theatre), contains('disk full'));
    expect(c.settings.appSkin, AppSkinId.obsidianStudio);
    expect(c.settingsStore.load().transcriptFontScale, TranscriptFontScale.large);
  });

  for (final (wide, scale) in [(true, 1.0), (false, 1.0), (false, 2.0)]) {
    testWidgets('selected demo has one accessible Start and Stop (wide: $wide, text: ${scale}x)', (tester) async {
      display(tester, wide: wide, scale: scale);
      final c = controllerFor(tester)..setEngine(EngineChoice.offlineDemo);
      expect(c.saveKey('sk-fake-key-for-tests'), isNull);
      await tester.pumpWidget(LiveTranslatorApp(controller: c));
      expectExcludedControlsAbsent();
      expect(find.text('Start Offline Demo'), findsOneWidget);
      expect(find.text('EN ↔ 中文'), findsOneWidget);
      expect(keyed('sidebar-appearance-card'), wide ? findsOneWidget : findsNothing);
      expect(keyed('strip-engine-pill'), wide ? findsNothing : findsOneWidget);
      if (wide) {
        final first = tester.getTopLeft(keyed('speaker-1'));
        final second = tester.getTopLeft(keyed('speaker-2'));
        expect(first.dy, second.dy);
        expect(first.dx, greaterThan(360));
        expect(second.dx, greaterThan(first.dx));
      } else {
        expect(keyed('bubbles-view'), findsOneWidget);
        expect(tester.getBottomLeft(keyed('start-stop')).dy, lessThanOrEqualTo(732));
      }
      final label = tester.renderObject<RenderBox>(find.text('Start Offline Demo'));
      expect(label.getMaxIntrinsicHeight(label.size.width), lessThanOrEqualTo(label.size.height + 0.01));
      final point = tester.getCenter(keyed('start-stop'));
      try {
        await tester.tapAt(point);
        await tester.pump();
        expect(keyed('demo'), findsNothing);
        await wait(tester, 1);
        expect(c.session!.mode, 'offline_demo');
        expect(c.running, isTrue);
        expect(find.text('Stop Offline Demo'), findsOneWidget);
        expect(tester.widget<IconButton>(keyed('open-history-btn')).onPressed, isNotNull);
        expect(find.byTooltip('History (read-only during call)'), findsOneWidget);
        final settings = find.ancestor(of: find.byTooltip('Settings'), matching: find.byType(IconButton));
        expect(tester.widget<IconButton>(settings).onPressed, isNotNull);
        expect(tester.takeException(), isNull);
        await tester.tap(keyed('start-stop'));
        await tester.pump();
        expect(c.running, isFalse);
      } finally {
        final stopped = c.stop();
        await wait(tester, 5);
        await stopped;
      }
    });
  }

  for (final scale in [1.0, 1.5, 2.0]) {
    testWidgets('phone appearance changes a running transcript live at ${scale}x system text', (tester) async {
      display(tester, scale: scale);
      final c = controllerFor(tester)..setEngine(EngineChoice.offlineDemo);
      await tester.pumpWidget(LiveTranslatorApp(controller: c));
      await tester.tap(keyed('start-stop'));
      await wait(tester, 5);
      final sameSession = c.session;
      await press(tester, keyed('skin-picker-btn'));
      for (final skin in AppSkinId.values) {
        expect(keyed('skin-card-${skin.id}'), findsOneWidget);
      }
      await press(tester, keyed('skin-card-odysseus_ivory'));
      expect(c.settings.appSkin, AppSkinId.odysseusIvory);
      expect(Theme.of(tester.element(find.byType(AppearanceSheet))).brightness, Brightness.light);
      await press(tester, find.text('Theatre'));
      expect(find.text('132%'), findsOneWidget);
      expect(c.settingsStore.load().transcriptFontScale, TranscriptFontScale.theatre);
      await press(tester, keyed('close-appearance-sheet'));
      expect(c.session, sameSession);
      expect(c.running, isTrue);
      final translated = tester.widget<Text>(find.text('你好，谢谢你今天来见我。'));
      expect(translated.style!.fontSize, closeTo(18 * 1.32, 0.001));
      expect(translated.style!.color, const Color(0xFF162032));
      expect(tester.takeException(), isNull);
      await press(tester, keyed('ear-split-pill'));
      await press(tester, find.text('Both Ears').last);
      expect(c.settingsStore.load().earSplit, EarSplit.both);
      expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'All Audio')).onPressed, isNotNull);
      await tester.binding.handlePopRoute();
      await wait(tester, 0.5);
      await tester.tap(keyed('start-stop'));
      await wait(tester, 5);
    });
  }

  testWidgets('quick ears, all four Settings tabs, Skins, safe scroll end and themed routes', (tester) async {
    display(tester);
    final c = controllerFor(tester, ops: FileOps(pause: (_) {}));
    await tester.pumpWidget(LiveTranslatorApp(controller: c));
    expect(tester.widget<Text>(keyed('strip-engine-title')).data, 'Qwen 3.8');
    await press(tester, keyed('ear-split-pill'));
    await press(tester, find.text('Both Ears').last);
    expect(c.settingsStore.load().earSplit, EarSplit.both);
    await press(tester, find.text('All Audio'));
    expect(keyed('device-check'), findsOneWidget);
    expect(tester.widget<TabBar>(find.byType(TabBar)).tabs.map((t) => (t as Tab).text),
        ['Models', 'Audio', 'Glossary', 'Keys']);
    await press(tester, find.text('Glossary'));
    await press(tester, find.text('Add term'));
    await tester.enterText(find.widgetWithText(TextField, 'English'), 'invoice');
    await tester.enterText(find.widgetWithText(TextField, 'Mandarin'), '发票');
    await press(tester, find.text('Save glossary'));
    expect(c.glossaryStore.load(), {'invoice': '发票'});
    await press(tester, find.text('Keys'));
    expect(find.text('Key missing'), findsNWidgets(3));
    expect(tester.widget<TextField>(keyed('key-field')).obscureText, isTrue);
    await press(tester, keyed('settings-skin-btn'));
    await press(tester, keyed('skin-card-nordic_daylight'));
    await press(tester, keyed('close-appearance-sheet'));
    expect(find.text('Key missing'), findsNWidgets(3));
    await press(tester, find.text('Models'));
    await press(tester, keyed('engine-picker'));
    await press(tester, find.text('Offline Demo (No network, no sound)').last);
    expect(c.settingsStore.load().engine, EngineChoice.offlineDemo);
    final last = find.textContaining('Calls are kept in');
    expect(await bottomAtEnd(tester, find.byType(SettingsView), last), lessThanOrEqualTo(732));
    await press(tester, keyed('close-settings-sheet'));
    await press(tester, keyed('strip-engine-pill'));
    expect(find.text('Recognizer'), findsNothing);
    await press(tester, keyed('close-settings-sheet'));
    await tester.tap(find.byTooltip('History'));
    await tester.pumpAndSettle();
    expect(AppTheme.of(tester.element(find.byType(HistoryView))).skinId, AppSkinId.nordicDaylight);
    final history = find.descendant(of: find.byType(HistoryView), matching: find.byType(Scaffold));
    expect(tester.widget<Scaffold>(history).backgroundColor, const Color(0xFFF1F5F9));
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Show Partner'));
    await tester.pumpAndSettle();
    expect(AppTheme.of(tester.element(find.byType(PartnerView))).skinId, AppSkinId.nordicDaylight);
    final partner = find.descendant(of: find.byType(PartnerView), matching: find.byType(Scaffold));
    expect(tester.widget<Scaffold>(partner).backgroundColor, Colors.white);
    expect((tester.widget<IconButton>(keyed('flip')).icon as Icon).color, const Color(0xFF1D4ED8));
    expect(tester.takeException(), isNull);
  });

  testWidgets('a keyed session keeps its recognizer, microphone and journal when the sidebar changes appearance',
      (tester) async {
    display(tester, wide: true);
    final mic = FakeMic();
    final c = controllerFor(tester, microphone: mic, ops: FileOps(pause: (_) {}));
    c.saveKey('sk-fake-key-for-tests');
    await tester.pumpWidget(LiveTranslatorApp(controller: c));
    await press(tester, keyed('start-stop'));
    await wait(tester, 4);
    final active = c.session!;
    expect(active.mode, 'live');
    expect(find.text('早上好。'), findsOneWidget);
    await press(tester, keyed('sidebar-appearance-card'));
    await press(tester, keyed('skin-card-imperial_lounge'));
    await press(tester, find.text('Large'));
    await press(tester, keyed('close-appearance-sheet'));
    expect(c.session, active);
    expect((mic.starts, mic.stops, active.book.totalSentences, c.mixer.isOpen), (1, 0, 1, true));
    expect(find.text('Skin · Velvet & Gold'), findsOneWidget);
    expect(find.text('LUXE DARK · Text Large'), findsOneWidget);
    await press(tester, find.text('Both Ears'));
    expect(c.settings.earSplit, EarSplit.both);
    await press(tester, keyed('start-stop'));
    await wait(tester, 5);
    expect(c.listCalls().single.id, active.journal.callId);
    expect(c.loadCall(active.journal.callId)!.sentences, hasLength(1));
    await tester.tap(find.byTooltip('History'));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: find.byType(HistoryView), matching: find.text('Good morning.')));
    await tester.pumpAndSettle();
    expect(tester.widget<Card>(find.descendant(of: find.byType(CallView), matching: find.byType(Card))).color,
        const Color(0xFF130F17));
    await tester.pump(const Duration(seconds: 15));
  });

  testWidgets('phone Settings keeps its last control above the navigation bar at 200% text', (tester) async {
    display(tester, scale: 2);
    final c = controllerFor(tester);
    await tester.pumpWidget(LiveTranslatorApp(controller: c));
    await press(tester, find.byTooltip('Settings'));
    for (final (tab, last) in [
      ('Models', find.textContaining('Calls are kept in')), ('Audio', keyed('device-check')),
      ('Glossary', find.text('Save glossary')), ('Keys', find.text('Save')),
    ]) {
      await press(tester, find.text(tab));
      expect(await bottomAtEnd(tester, find.byType(SettingsView), last), lessThanOrEqualTo(732));
      expect(tester.takeException(), isNull, reason: tab);
    }
    await press(tester, keyed('close-settings-sheet'));
  });

  testWidgets('Windows shortcuts ignore held Start and open skins; Back can keep or stop the session', (tester) async {
    display(tester, wide: true);
    final c = controllerFor(tester);
    c.setEngine(EngineChoice.offlineDemo);
    final exits = <(bool?, int)>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemNavigator.pop') {
        exits.add((c.session?.stopped, c.unsavedLines));
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(LiveTranslatorApp(controller: c));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyS);
    await wait(tester, 0.5);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyS);
    expect(c.running, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await wait(tester, 0.5);
    expect(find.byType(AppearanceSheet), findsOneWidget);
    expect(find.byType(SegmentedButton<TranscriptFontScale>), findsOneWidget);
    await press(tester, keyed('close-appearance-sheet'));
    await tester.binding.handlePopRoute();
    await wait(tester, 0.5);
    expect(find.text('Offline Demo Active'), findsOneWidget);
    await press(tester, find.text('Keep Translating'));
    expect(c.running, isTrue);
    expect(exits, isEmpty);
    await tester.binding.handlePopRoute();
    await wait(tester, 0.5);
    await press(tester, find.text('Stop & Exit'));
    await wait(tester, 5);
    expect(c.session!.stopped, isTrue);
    expect(c.listCalls().single.endedAt, isNotNull);
    expect(exits, [(true, 0)]);
  });
}
