import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/figures.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/ui/app.dart';
import 'package:live_translator_2/ui/controller.dart';
import 'package:live_translator_2/ui/live_view.dart';
import 'package:live_translator_2/ui/partner_view.dart';
import 'package:live_translator_2/ui/settings_view.dart';
import 'package:live_translator_2/ui/theme.dart';
import 'package:live_translator_2/ui/transcript_views.dart';

import 'app_smoke_test.dart' show wait;
import 'fakes/fake_audio.dart' show FakeAudio;
import 'part1_ui_skins_test.dart' show controllerFor, keyed, press;
import 'part3_bubbles_split_test.dart' show add, fixture, inside, screen, showView;

const _screens = [(Size(360, 640), 1.0), (Size(320, 568), 2.0), (Size(1280, 800), 1.0)];
const _mismatch = '数字可能有误 · Figures differ';
const _glossaryNote = 'Applied live on Qwen 3.8 (up to 200 terms) and OpenRouter (up to 60 terms). '
    'Not used by Gemini 4.';

void _screen(WidgetTester t, Size logicalSize, double scale) {
  screen(t, logicalSize, scale: scale);
  t.view.devicePixelRatio = scale;
  t.view.physicalSize = logicalSize * scale;
}

Future<void> _edit(WidgetTester t, Finder field, String value) async {
  await t.ensureVisible(field);
  await t.enterText(field, value);
  await t.testTextInput.receiveAction(TextInputAction.done);
  await t.pumpAndSettle();
}

Future<void> _back(WidgetTester t) async {
  await t.binding.handlePopRoute();
  await t.pumpAndSettle();
}

void main() {
  for (final (size, scale) in _screens) {
    testWidgets('layout defaults follow width until a layout is chosen at $size × $scale', (t) async {
      _screen(t, size, scale);
      final c = controllerFor(t)..setAppSkin(AppSkinId.shenzhenJade);
      expect(c.settingsStore.load().toJson(), isNot(contains('transcript_view_mode')));
      await t.pumpWidget(LiveTranslatorApp(controller: c));
      final wide = size.width >= 820;
      expect(find.byType(wide ? SpeakersView : BubblesView), findsOneWidget);
      // Explicitly choosing even the current default pins it across a resize and a relaunch.
      if (wide) {
        await press(t, inside(keyed('sidebar-view-mode-segmented'), find.text('Speakers')));
      } else {
        await press(t, keyed('view-mode-menu-btn'));
        await press(t, find.text('Chat Bubbles'));
      }
      expect(c.settingsStore.load().toJson()['transcript_view_mode'], wide ? 'speakers' : 'bubbles');
      t.view.physicalSize = (wide ? const Size(360, 640) : const Size(1280, 800)) * scale;
      await t.pump();
      expect(find.byType(wide ? SpeakersView : BubblesView), findsOneWidget);
      final reopened = AppController(paths: c.paths, clock: c.clock, backend: FakeAudio(c.clock), windows: true);
      await t.pumpWidget(LiveTranslatorApp(controller: reopened));
      expect(find.byType(wide ? SpeakersView : BubblesView), findsOneWidget);
      await t.pumpWidget(const SizedBox());
      reopened.dispose();
    });

    testWidgets('paired cards, progress and a figure warning on its own side at $size × $scale', (t) async {
      _screen(t, size, scale);
      final s = fixture(controllerFor(t));
      await showView(t, SplitView(session: s));
      expect(find.text('Ready to Translate'), findsNWidgets(2));
      s.status = SessionStatus.running;
      await showView(t, SplitView(session: s));
      expect(find.text('Listening…'), findsNWidgets(2));
      s.status = SessionStatus.stopped;
      await showView(t, SplitView(session: s));
      expect(find.text('Ready to Translate'), findsNWidgets(2));
      add(s.book, Lang.en, 'Pay 12.', '付20。').figures = checkFigures('Pay 12.', '付20。');
      final incoming = add(s.book, Lang.zh, '请坐。', null)..arriving = 'Please';
      await showView(t, SpeakersView(session: s));
      final lists = t.widgetList<ListView>(find.byType(ListView));
      expect(lists, hasLength(2));
      expect(lists.every((list) => list.reverse && list.childrenDelegate is SliverChildBuilderDelegate), isTrue);
      final card = find.widgetWithText(TurnCard, '付20。');
      expect(inside(card, find.text('Pay 12.')), findsOneWidget);
      expect(inside(card, find.text('Figures differ')), findsOneWidget);
      expect(t.getTopLeft(find.text('付20。')).dy, lessThan(t.getTopLeft(find.text('Pay 12.')).dy));
      expect(inside(find.widgetWithText(TurnCard, 'Please'), find.text('translating...')), findsOneWidget);
      for (final filter in [DirectionFilter.you, DirectionFilter.them]) {
        await showView(t, BubblesView(session: s, directionFilter: filter));
        expect(find.text('Paused (${filter.label} only)'), findsOneWidget);
        expect(inside(keyed('bubble-t2'), find.text('Please')), findsOneWidget);
        expect(inside(keyed('bubble-t2'), find.text('translating...')), findsOneWidget);
      }
      await showView(t, SplitView(session: s));
      for (final (half, warned) in [(keyed('split-partner-half'), true), (keyed('split-you-half'), false)]) {
        expect(inside(half, find.text(_mismatch)), warned ? findsOneWidget : findsNothing);
        final danger = AppTheme.of(t.element(half)).accentDanger;
        final borders = find.byWidgetPredicate((w) {
          if (w is! Container || w.decoration is! BoxDecoration) return false;
          final border = (w.decoration! as BoxDecoration).border;
          return border is Border && border.top.color == danger && border.top.width >= 2;
        });
        expect(find.descendant(of: half, matching: borders, matchRoot: true), warned ? findsOneWidget : findsNothing);
      }
      expect(inside(keyed('split-you-half'), find.text('translating...')), findsOneWidget);
      incoming.translation = 'Please sit.';
      await showView(t, SplitView(session: s));
      expect(find.text('translating...'), findsNothing);
      expect(t.takeException(), isNull);
    });

    testWidgets('full-screen Settings protects glossary and key drafts across tabs at $size × $scale', (t) async {
      _screen(t, size, scale);
      final c = controllerFor(t);
      await t.pumpWidget(LiveTranslatorApp(controller: c));
      await press(t, find.byTooltip('Settings'));
      await t.pumpAndSettle();
      final settings = find.byType(SettingsView);
      expect(t.getRect(inside(settings, find.byType(Scaffold))), Offset.zero & size);
      await press(t, find.text('Glossary'));
      expect(t.widget<Text>(keyed('glossary-engine-note')).data, _glossaryNote);
      await press(t, find.text('Add term'));
      await _edit(t, find.widgetWithText(TextField, 'English'), 'station');
      await _edit(t, find.widgetWithText(TextField, 'Mandarin'), '车站');
      await press(t, find.text('Keys'));
      expect(keyed('stock-voice-field'), findsNothing);
      expect(find.text('Your Enrolled Qwen Voice ID'), findsOneWidget);
      await press(t, keyed('keys-advanced-tile'));
      expect(keyed('alibaba-region'), findsOneWidget);
      expect(keyed('workspace-id-field'), findsOneWidget);
      await _edit(t, keyed('stock-voice-field'), 'Rose');
      await press(t, keyed('self-rights-checkbox'));
      await press(t, find.text('Models'));
      await _back(t);
      expect(find.text('Unsaved Changes'), findsOneWidget);
      await press(t, find.text('Keep Editing'));
      expect(settings, findsOneWidget);
      expect(c.glossary, isEmpty);
      expect(c.keys.stockVoice, 'Tina');
      await press(t, keyed('close-settings-sheet'));
      await press(t, find.text('Save & Exit'));
      expect(settings, findsNothing);
      expect(c.glossaryStore.load(), {'station': '车站'});
      expect(c.keys.stockVoice, 'Rose');
      expect(c.keys.voiceRightsConfirmedSelf, isTrue);

      await press(t, find.byTooltip('Settings'));
      await press(t, find.text('Keys'));
      await _edit(t, keyed('self-voice-id-field'), 'fixture-voice');
      await _back(t);
      await press(t, find.text('Discard'));
      expect(settings, findsNothing);
      expect(c.keys.selfVoiceId, isEmpty);
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('an unset layout changes at exactly 820 logical pixels', (t) async {
    screen(t, const Size(819, 800));
    final c = controllerFor(t);
    await t.pumpWidget(LiveTranslatorApp(controller: c));
    expect(keyed('bubbles-view'), findsOneWidget);
    t.view.physicalSize = const Size(820, 800);
    await t.pump();
    expect(find.byType(SpeakersView), findsOneWidget);
    expect(c.settings.transcriptViewMode, isNull);
  });

  testWidgets('a partial updates the transcript while only a skin change rebuilds MaterialApp', (t) async {
    final c = controllerFor(t)..saveKey('sk-fake-key-for-tests');
    await t.pumpWidget(LiveTranslatorApp(controller: c));
    await press(t, keyed('start-stop'));
    final s = c.session!;
    final root = t.widget<MaterialApp>(find.byType(MaterialApp));
    s.book.setPartial('Keep listening', startSample: 0);
    s.changed();
    await t.pump();
    expect(find.text('Keep listening'), findsOneWidget);
    expect(t.widget<MaterialApp>(find.byType(MaterialApp)), same(root));
    expect(c.setAppSkin(AppSkinId.odysseusIvory), isNull);
    await t.pump();
    expect(t.widget<MaterialApp>(find.byType(MaterialApp)), isNot(same(root)));
    final stopped = c.stop();
    await wait(t, 3);
    await stopped;
    await t.pumpWidget(const SizedBox());
    c.dispose();
  });

  testWidgets('automatic Echo Guard shows the speaker route and switching back clears its banner', (t) async {
    screen(t, const Size(1280, 800));
    final c = controllerFor(t), s = fixture(c)..status = SessionStatus.running;
    s.setAudioMode(AudioRoutingMode.speakerEchoGuard, outputFallback: true);
    await t.pumpWidget(LiveTranslatorApp(controller: c));
    final banner = find.text('Output changed — Echo Guard enabled (tap Speaker to switch back)');
    expect(banner, findsOneWidget);
    final chip = keyed('sidebar-audio-mode-chip');
    expect(inside(chip, find.text('Speaker · Echo Guard')), findsOneWidget);
    await press(t, chip);
    expect([s.audioMode, c.settingsStore.load().audioMode],
        [AudioRoutingMode.headsetFullDuplex, AudioRoutingMode.headsetFullDuplex]);
    expect(banner, findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('invalid drafts survive Save & Exit and reverting the last edit leaves Settings clean', (t) async {
    screen(t, const Size(360, 640));
    final c = controllerFor(t);
    await t.pumpWidget(LiveTranslatorApp(controller: c));
    await press(t, find.byTooltip('Settings'));
    await press(t, find.text('Glossary'));
    await press(t, find.text('Add term'));
    await _edit(t, find.widgetWithText(TextField, 'English'), 'port');
    await _back(t);
    await press(t, find.text('Save & Exit'));
    expect(find.byType(SettingsView), findsOneWidget);
    expect(find.text('port'), findsOneWidget);
    expect(c.glossary, isEmpty);
    await _edit(t, find.widgetWithText(TextField, 'Mandarin'), '港口');
    await press(t, find.text('Keys'));
    await _edit(t, keyed('key-field'), 'sk-sp-refused-fixture');
    await press(t, find.text('Models'));
    await _back(t);
    await press(t, find.text('Save & Exit'));
    expect(keyed('key-field'), findsOneWidget);
    expect(c.keys.hasKey, isFalse);
    expect(t.widget<TextField>(keyed('key-field')).controller!.text, 'sk-sp-refused-fixture');
    await _edit(t, keyed('key-field'), '');
    await _back(t);
    await press(t, find.text('Discard'));
    expect(c.glossary, isEmpty);
    await t.pumpAndSettle();
    await press(t, find.byTooltip('Settings'));
    await press(t, find.text('Keys'));
    await press(t, keyed('self-rights-checkbox'));
    await _back(t);
    await press(t, find.text('Keep Editing'));
    await press(t, keyed('self-rights-checkbox'));
    await _back(t);
    expect(find.byType(SettingsView), findsNothing);
    expect(c.keys.voiceRightsConfirmedSelf, isFalse);
  });

  testWidgets('Qwen enrollment and Gemini live copying retain independent choices', (t) async {
    screen(t, const Size(360, 640));
    final c = controllerFor(t)..saveKeys((k) => k.saveProfile(selfVoiceId: 'test-enrollment'));
    await t.pumpWidget(LiveTranslatorApp(controller: c));
    await press(t, find.byTooltip('Settings'));
    final enrolled = keyed('qwen-voice-enrolled');
    expect(t.widget<RadioListTile<bool>>(enrolled).enabled, isFalse);
    await press(t, find.text('Confirm voice rights in Keys'));
    await press(t, keyed('self-rights-checkbox'));
    await press(t, find.text('Save'));
    await press(t, find.text('Models'));
    await press(t, enrolled);
    expect(c.voicePolicy.forQwen(Lang.en, DirectionFilter.you).name, 'test-enrollment');
    expect(find.text('Qwen Other-Speaker Clone Frequency'), findsOneWidget);
    expect(keyed('clone-frequency'), findsOneWidget);
    c.setEngine(EngineChoice.gemini4Live);
    await t.pump();
    expect(t.widget<SwitchListTile>(keyed('clone-self-switch')).value, isFalse);
    await press(t, keyed('clone-self-switch'));
    c.setEngine(EngineChoice.qwenLive);
    await t.pump();
    await press(t, keyed('qwen-voice-stock'));
    expect(c.voicePolicy.forQwen(Lang.en, DirectionFilter.you).frequency, isNull);
    c.setEngine(EngineChoice.gemini4Live);
    await t.pump();
    expect(t.widget<SwitchListTile>(keyed('clone-self-switch')).value, isTrue);
    expect(c.settingsStore.load().useEnrolledQwenVoice, isFalse);
  });

  testWidgets('a card follows its own speaker, and a pin survives scrolling out of memory', (t) async {
    final c = controllerFor(t);
    final s = fixture(c);
    add(s.book, Lang.en, 'First', '一');
    add(s.book, Lang.zh, '二', 'Second');
    Future<void> draw() => showView(t, PartnerView(controller: c, turnId: 't1'));
    await draw();
    expect(find.text('First'), findsOneWidget);
    add(s.book, Lang.zh, '继续', 'continues');
    await draw();
    expect(find.text('First'), findsOneWidget, reason: 'extending the current turn is not a newer turn');
    add(s.book, Lang.en, 'Third', '三');
    await draw();
    expect(find.text('Third'), findsOneWidget);
    await press(t, find.byTooltip('Lock on this turn'));
    for (var i = 0; i < 121; i++) {
      add(s.book, i.isEven ? Lang.zh : Lang.en, 'line $i', 'translation $i');
    }
    await draw();
    expect(find.text('Third'), findsOneWidget);
    expect(s.book.turns.any((turn) => turn.id == 't3'), isFalse);
    await press(t, keyed('partner-lock-btn'));
    expect(find.text('line 119'), findsOneWidget);
    expect(find.byTooltip('Lock on this turn'), findsOneWidget);
  });

  testWidgets('an older Qwen opt-in without an enrolled ID starts on Stock Voice', (t) async {
    final c = controllerFor(t)..saveKeys((k) => k.saveProfile(voiceRightsConfirmedSelf: true));
    c.saveSettings(AppSettings.fromJson({'engine': 'qwen_live', 'clone_self_en_to_zh': true}));
    c.setDirectionFilter(DirectionFilter.you);
    await t.pumpWidget(LiveTranslatorApp(controller: c));
    await press(t, find.byTooltip('Settings'));
    expect(t.widget<RadioGroup<bool>>(find.byType(RadioGroup<bool>)).groupValue, isFalse);
    expect(t.widget<RadioListTile<bool>>(keyed('qwen-voice-enrolled')).enabled, isFalse);
    expect(c.voicePolicy.forQwen(Lang.en, DirectionFilter.you), (name: 'Tina', frequency: null));
  });

  testWidgets('editing the next Gemini voice preserves an older enrolled Qwen choice mid-conversation', (t) async {
    screen(t, const Size(360, 640));
    final c = controllerFor(t)
      ..saveKeys((k) => k.saveProfile(apiKey: 'fixture', selfVoiceId: 'my-id', voiceRightsConfirmedSelf: true))
      ..saveSettings(AppSettings.fromJson({'engine': 'qwen_live', 'clone_self_en_to_zh': true}))
      ..setDirectionFilter(DirectionFilter.you);
    await t.pumpWidget(LiveTranslatorApp(controller: c));
    await press(t, keyed('start-stop'));
    await press(t, find.byTooltip('Settings'));
    c.setEngine(EngineChoice.gemini4Live);
    await t.pump();
    expect(find.text('Your Voice (EN → 中文)'), findsOneWidget);
    final gemini = keyed('clone-self-switch');
    expect(t.widget<SwitchListTile>(gemini).value, isTrue);
    await press(t, gemini);
    expect(t.widget<SwitchListTile>(gemini).value, isFalse);
    expect(c.voicePolicy.forQwen(Lang.en, DirectionFilter.you), (name: 'my-id', frequency: 'never'));
    await press(t, keyed('qwen-voice-stock'));
    expect(c.voicePolicy.forQwen(Lang.en, DirectionFilter.you).frequency, isNull);
    await press(t, keyed('close-settings-sheet'));
    await press(t, keyed('start-stop'));
    await wait(t, 3);
    await t.pump(const Duration(seconds: 15));
  });

  testWidgets('the compact strip uses the active engine and counts reconnects through stopping', (t) async {
    screen(t, const Size(320, 568), scale: 2);
    final c = controllerFor(t);
    await t.pumpWidget(LiveTranslatorApp(controller: c));
    for (final (engine, title) in [(EngineChoice.qwenLive, 'Qwen 3.8'), (EngineChoice.gemini4Live, 'Gemini 4'),
        (EngineChoice.openrouterText, 'OpenRouter'), (EngineChoice.offlineDemo, 'Offline Demo')]) {
      c.setEngine(engine);
      await t.pump();
      expect(t.widget<Text>(keyed('strip-engine-title')).data, title);
    }
    final s = fixture(c);
    c.activeEngine = EngineChoice.gemini4Live;
    add(s.book, Lang.en, 'Hi', '你好');
    s.link.reconnects = 3;
    for (final status in [SessionStatus.running, SessionStatus.stopping, SessionStatus.stopped]) {
      s.status = status;
      c.setEngine(EngineChoice.openrouterText);
      await t.pump();
      final live = status != SessionStatus.stopped;
      expect(t.widget<Text>(keyed('strip-engine-title')).data, live ? 'Gemini 4' : 'OpenRouter');
      expect(keyed('strip-reconnect-badge'), live ? findsOneWidget : findsNothing);
      if (live) {
        expect(find.text('↻ 3'), findsOneWidget);
        expect(find.textContaining('0:00 · 1 sentence'), findsOneWidget);
      }
    }
    expect(t.takeException(), isNull);
  });

  testWidgets('only a live voice engine can grant consent, even when browsing OpenRouter', (t) async {
    screen(t, const Size(360, 640));
    final c = controllerFor(t);
    await t.pumpWidget(LiveTranslatorApp(controller: c));
    await press(t, find.byTooltip('Settings'));
    expect(find.text('Your Voice (EN → 中文)'), findsOneWidget);
    expect(find.text('Clone my voice on Qwen EN → ZH'), findsNothing);
    final consent = keyed('other-speaker-consent-switch');
    expect(t.widget<SwitchListTile>(consent).onChanged, isNull);
    expect(find.text('Available once a live conversation starts — resets OFF every call.'), findsOneWidget);
    c.setOtherSpeakerConsent(true);
    expect(c.otherSpeakerConsent, isFalse);
    await press(t, keyed('close-settings-sheet'));
    await t.pumpAndSettle();
    c.saveKey('fixture');
    await press(t, keyed('start-stop'));
    await press(t, find.byTooltip('Settings'));
    c.setEngine(EngineChoice.openrouterText);
    await t.pump();
    expect(find.text('Your Voice (EN → 中文)'), findsOneWidget);
    expect(t.widget<SwitchListTile>(consent).onChanged, isNotNull);
    await press(t, consent);
    await press(t, find.text('Yes, They Consented'));
    expect(c.otherSpeakerConsent, isTrue);
    await press(t, keyed('close-settings-sheet'));
    await press(t, keyed('start-stop'));
    await wait(t, 3);
    expect(c.otherSpeakerConsent, isFalse);
    await t.pump(const Duration(seconds: 15));
  });

  testWidgets('speaker routing disables ear split and restores the selected ear layout on headset', (t) async {
    screen(t, const Size(360, 640));
    final c = controllerFor(t)..setAudioMode(AudioRoutingMode.speakerEchoGuard);
    await t.pumpWidget(LiveTranslatorApp(controller: c));
    await press(t, keyed('ear-split-pill'));
    final selector = find.byType(SegmentedButton<EarSplit>);
    expect(t.widget<SegmentedButton<EarSplit>>(selector).onSelectionChanged, isNull);
    expect(t.widget<Text>(keyed('ear-split-speaker-note')).data,
        'In Speaker mode both voices play centered on the speaker.');
    await press(t, find.text('Headset Mode'));
    expect(keyed('ear-split-speaker-note'), findsNothing);
    await press(t, inside(selector, find.text('Both Ears')));
    expect(c.settings.earSplit, EarSplit.both);
  });

  testWidgets('silent device check shows two results before its JSON is expanded', (t) async {
    screen(t, const Size(360, 640));
    final c = controllerFor(t);
    await t.pumpWidget(LiveTranslatorApp(controller: c));
    await press(t, find.byTooltip('Settings'));
    await press(t, find.text('Audio'));
    await press(t, keyed('device-check'));
    await wait(t, 6);
    final summary = keyed('device-check-summary');
    expect(inside(summary, find.text('Microphone: OK (16 kHz, 5.0 s)')), findsOneWidget);
    expect(inside(summary, find.text('Audio Output: OK')), findsOneWidget);
    expect(inside(summary, find.byIcon(Icons.check_circle_outline)), findsNWidgets(2));
    expect(find.textContaining('"checked_at"'), findsNothing);
    await press(t, find.text('Technical details (JSON)'));
    expect(find.textContaining('"checked_at"'), findsOneWidget);
  });

  testWidgets('recording usage updates while Models stays open', (t) async {
    final c = controllerFor(t, ops: FileOps());
    fixture(c).status = SessionStatus.running;
    await t.pumpWidget(MaterialApp(home: SettingsView(controller: c)));
    final usage = find.textContaining('Recordings on device:');
    await t.pump();
    expect(t.widget<Text>(usage).data, contains('0.0 MB'));
    // Synthetic storage fixture in this test's temporary directory.
    c.paths.sessionsDir.createSync(recursive: true);
    File('${c.paths.sessionsDir.path}/session_fixture.wav').writeAsBytesSync(List.filled(1024 * 1024, 0));
    await t.pump(const Duration(seconds: 5));
    await t.pump();
    expect(t.widget<Text>(usage).data, contains('1.0 MB'));
    expect(t.widget<Text>(usage).data, contains('1.5 GB'));
    expect(t.widget<Text>(usage).data, contains('latest call kept'));
    expect(t.widget<Text>(usage).data, contains('14 days'));
    await t.pumpWidget(const SizedBox());
  });
}
