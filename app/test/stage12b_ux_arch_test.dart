import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/figures.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/store/export.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/store/journal.dart';
import 'package:live_translator_2/ui/app.dart';
import 'package:live_translator_2/ui/history_view.dart';
import 'package:live_translator_2/ui/home_controls.dart';
import 'package:live_translator_2/ui/turn_presentation.dart';

import 'app_smoke_test.dart' show wait;
import 'part1_ui_skins_test.dart' show controllerFor, keyed, press;
import 'part3_bubbles_split_test.dart' show add, fixture, inside, screen;

void _target(WidgetTester t, Finder finder) {
  final size = t.getSize(finder);
  expect(size.shortestSide, greaterThanOrEqualTo(44), reason: '$finder has size $size');
}

void main() {
  for (final size in [const Size(320, 568), const Size(360, 640)]) {
    testWidgets('phone controls, full-screen and speaker actions at $size with double text', (t) async {
      screen(t, size, scale: 2);
      final c = controllerFor(t, ops: FileOps());
      final s = fixture(c)..status = SessionStatus.running;
      final line = add(s.book, Lang.en, 'Pay 12', '付20')..figures = checkFigures('Pay 12', '付20');
      s.book.assignSpeaker(line, 'spk_1', 'Lin');
      await t.pumpWidget(LiveTranslatorApp(controller: c));
      _target(t, find.byType(DirectionFilterSelector));
      for (final label in ['Both', 'You', 'Them']) {
        _target(t, inside(find.byType(DirectionFilterSelector), find.widgetWithText(TextButton, label)));
      }
      for (final tip in ['Show Partner', 'History (read-only during call)', 'Appearance & Skins', 'Settings']) {
        _target(t, find.ancestor(of: find.byTooltip(tip), matching: find.byType(IconButton)));
      }
      for (final name in ['view-mode-menu-btn', 'strip-engine-pill', 'ear-split-pill', 'start-stop']) {
        _target(t, keyed(name));
      }
      expect(find.bySemanticsLabel('Translation running'), findsOneWidget);
      for (final mode in TranscriptViewMode.values) {
        c.setTranscriptViewMode(mode);
        await t.pump();
        _target(t, find.byType(SpeakerChip));
        expect(find.byTooltip('Show Partner full-screen'), findsOneWidget);
        _target(t, mode == TranscriptViewMode.speakers
            ? find.widgetWithIcon(IconButton, Icons.fullscreen) : keyed('show-partner-t1'));
        expect(t.takeException(), isNull, reason: mode.name);
      }
      c.setTranscriptViewMode(TranscriptViewMode.speakers);
      c.setDirectionFilter(DirectionFilter.them);
      await t.pump();
      expect(find.text('Paused (Them only)'), findsOneWidget);
      expect(find.textContaining('recording off'), findsOneWidget);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox.shrink());
      c.dispose();
    });
  }

  testWidgets('REC and warning semantics, and the visible cost of pausing a recorded side', (t) async {
    final c = controllerFor(t, ops: FileOps())
      ..saveKey('fixture')
      ..saveSettings(const AppSettings(saveSourceAudio: true, transcriptViewMode: TranscriptViewMode.speakers))
      ..setDirectionFilter(DirectionFilter.you);
    await t.pumpWidget(LiveTranslatorApp(controller: c));
    await press(t, keyed('start-stop'));
    expect(find.bySemanticsLabel('Recording microphone audio'), findsOneWidget);
    expect(find.textContaining('still recorded'), findsOneWidget);
    expect(find.textContaining('bill'), findsOneWidget);
    final book = c.session!.book;
    final line = add(book, Lang.en, 'Pay 12', '付20')..figures = checkFigures('Pay 12', '付20');
    book.assignSpeaker(line, 'spk_1', 'Lin');
    c.session!.changed();
    await t.pump();
    expect(find.bySemanticsLabel('Figures differ'), findsOneWidget);
    expect(find.bySemanticsLabel('Lin'), findsOneWidget);
    final stopped = c.stop();
    await wait(t, 5);
    await stopped;
    await t.pumpWidget(const SizedBox.shrink());
    c.dispose();
  });

  for (final active in [false, true]) {
    testWidgets('History badges, speaker search and whole Markdown clipboard, live $active', (t) async {
      final c = controllerFor(t, ops: FileOps());
      final j = FileJournal(c.paths.sessionsDir, 'session_fixture');
      j.append({'type': 'session_start', 'started_at': '2026-12-10T09:20:00'});
      j.append({'type': 'sentence', 'id': 's1', 'turn_id': 't1', 'lang': 'en', 'heard_text': 'Station',
          'state': 'not_translated', 'reason': 'off_pair'});
      j.append({'type': 'sentence', 'id': 's2', 'turn_id': 't2', 'lang': 'zh', 'heard_text': '发票',
          'translated_text': 'Invoice', 'speaker_id': 'spk_1', 'speaker_label': 'Lin', 'overlap': true,
          'state': 'text_only', 'translation_broken': true, 'figures': {'verdict': 'differ'}});
      j.append({'type': 'sentence', 'id': 's3', 'turn_id': 't3', 'lang': 'zh', 'heard_text': '네',
          'translated_text': 'Yes', 'detected_lang': 'ko', 'reheard': true, 'state': 'played'});
      j.append({'type': 'sentence', 'id': 's4', 'turn_id': 't4', 'lang': 'en', 'heard_text': '',
          'reason': 'stt_failed', 'state': 'not_translated'});
      j.append({'type': 'session_end', 'duration_ms': 20000});
      j.finish();
      final record = c.loadCall(j.callId)!;
      if (active) fixture(c).status = SessionStatus.running;
      String? copied;
      final messenger = t.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map<Object?, Object?>)['text'] as String;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
      screen(t, const Size(720, 1200));
      await t.pumpWidget(MaterialApp(home: CallView(controller: c, summary: record.summary)));
      await t.pumpAndSettle();
      for (final raw in ['t1', 'not_translated', 'off pair', 'played', 'stt_failed']) {
        expect(find.textContaining(raw), findsNothing);
      }
      for (final label in ['not translated', 'text only', '2+ voices', 'translation cut', 'Figures differ',
          '한국어', 're-heard', 'Could not transcribe speech']) {
        expect(find.widgetWithText(Tag, label), findsWidgets);
      }
      for (final query in ['发票', 'invoice', 'LIN']) {
        await t.enterText(keyed('call-search'), query);
        await t.pump();
        expect(find.text('Invoice'), findsOneWidget);
        expect(find.text('Station'), findsNothing);
      }
      expect(find.byTooltip('Copy transcript'), findsOneWidget);
      await press(t, keyed('copy-transcript'));
      expect(copied, renderMarkdown(record));
      expect(copied, contains('Station'));
      expect(find.text('Transcript copied.'), findsOneWidget);
      expect(c.isCallActive, active);
      await t.pumpWidget(const SizedBox.shrink());
      c.dispose();
    });
  }
}
