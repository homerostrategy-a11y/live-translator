import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/config/paths.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/clock.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/ui/app.dart';
import 'package:live_translator_2/ui/controller.dart';
import 'package:live_translator_2/ui/history_view.dart';
import 'package:live_translator_2/ui/settings_view.dart';
import 'package:local_audio_stream/local_audio_stream.dart';

import 'fakes/fake_audio.dart';
import 'fakes/fake_recognizer.dart';
import 'fakes/fake_translator.dart';
import 'fakes/fake_voice.dart';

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
  final scroll = find.descendant(of: screen, matching: find.byWidgetPredicate(
      (w) => w is Scrollable && w.axisDirection == AxisDirection.down)).first;
  final position = tester.state<ScrollableState>(scroll).position;
  do { // a lazy list knows its full length only once its end is built
    position.jumpTo(position.maxScrollExtent);
    await tester.pump();
  } while (position.pixels != position.maxScrollExtent);
  return tester.getBottomLeft(last).dy;
}

Future<void> wait(WidgetTester tester, double seconds) async {
  for (var ms = 0; ms < seconds * 1000; ms += 100) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// The app with a key, as on Homer's PC, but on fake stages and a fake microphone: nothing reaches a provider, a
/// device or a speaker. It counts what a live call makes and what reaches the stages; while [full], writes fail.
class _Keyed {
  _Keyed(WidgetTester tester) : clock = _TesterClock(tester) {
    audio = FakeAudio(clock);
    controller = AppController(
      paths: AppPaths.inFolder(dir, Directory(joinPath(dir.path, 'sessions'))),
      clock: clock,
      backend: audio,
      ops: FileOps(
          pause: (_) {},
          beforeAttempt: (_) {
            if (full) throw const FileSystemException('disk full (fake)');
          }),
      windows: true,
      stages: (keys, settings) {
        stagesMade++;
        return (
          recognizer: recognizer,
          translator: translator,
          voice: voice,
          prices: const StagePrices(),
          setup: const {'endpoint_host': 'fake'},
          close: () {},
        );
      },
      mic: (_) {
        final mic = FakeMic();
        mics.add(mic);
        return mic;
      },
    );
    expect(controller.saveKey('sk-fake-key-for-tests'), isNull);
  }

  final Directory dir = Directory.systemTemp.createTempSync('lt2_keyed_');
  final _TesterClock clock;
  late final FakeAudio audio;
  late final AppController controller;
  final FakeRecognizer recognizer = FakeRecognizer([Utterance('Good morning.', at: 1.0, seconds: 1.0)]);
  final FakeTranslator translator = FakeTranslator(answers: {'Good morning.': '早上好。'});
  final FakeVoice voice = FakeVoice();
  final List<FakeMic> mics = [];
  int stagesMade = 0;
  bool full = false;

  /// What of a live call was made or reached so far: stages, microphones, connections, requests, opened outputs.
  List<int> get liveCallParts => [
        stagesMade,
        mics.length,
        recognizer.connectCalls,
        translator.requests.length,
        voice.requests.length,
        audio.opens,
      ];
}

void main() {
  testWidgets('the app runs the offline demo, shows the partner, keeps the call in History, opens Settings',
      (tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final dir = Directory.systemTemp.createTempSync('lt2_app_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final clock = _TesterClock(tester);
    final audio = FakeAudio(clock);
    final paths = AppPaths.inFolder(dir, Directory(joinPath(dir.path, 'sessions')));
    final controller = AppController(paths: paths, clock: clock, backend: audio, ops: FileOps(pause: (_) {}));
    controller.saveSettings(const AppSettings(engine: EngineChoice.offlineDemo, saveSourceAudio: true));

    await tester.pumpWidget(LiveTranslatorApp(controller: controller));
    expect(find.text('Start Offline Demo'), findsOneWidget);
    expect(find.text('Speaker 1 · English'), findsOneWidget);
    expect(find.text('Speaker 2 · 中文'), findsOneWidget);

    // Start: the scripted conversation fills the cards.
    await tester.tap(find.byKey(const ValueKey('start-stop')));
    await wait(tester, 7);
    expect(find.text('Hello, thank you for meeting me today.'), findsOneWidget);
    expect(find.text('你好，谢谢你今天来见我。'), findsOneWidget);
    expect(find.text('Stop Offline Demo'), findsOneWidget);
    expect(audio.pushes, 0, reason: 'the demo never plays sound');

    // Show Partner follows the English speaker's Chinese translation.
    await tester.tap(find.byTooltip('Show Partner'));
    await wait(tester, 1.8);
    expect(find.text('你好，谢谢你今天来见我。'), findsOneWidget);
    RotatedBox partner() => tester.widget<RotatedBox>(find.byKey(const ValueKey('partner-text')));
    expect(partner().quarterTurns, 0);
    await tester.tap(find.byKey(const ValueKey('flip')));
    await tester.pump();
    expect(partner().quarterTurns, 2);
    await tester.pageBack();
    await wait(tester, 0.6);

    // Stop: every sentence ends final and the call is saved.
    await tester.tap(find.byKey(const ValueKey('start-stop')));
    await wait(tester, 3);
    expect(controller.session!.status, SessionStatus.stopped);
    expect(find.textContaining('Stopped'), findsOneWidget);

    // History: the call, its sentences, replay on the fake mixer, and the Markdown export.
    await tester.tap(find.byTooltip('History'));
    await wait(tester, 0.6);
    expect(find.textContaining('demo'), findsOneWidget);
    await tester.tap(find.text('Hello, thank you for meeting me today.'));
    await wait(tester, 0.6);
    await tester.tap(find.text('Heard').first);
    await tester.pump();
    expect(audio.pushes, greaterThan(0));
    await tester.tap(find.byTooltip('Export Markdown'));
    await tester.pump();
    expect(find.textContaining('Saved'), findsOneWidget);
    await tester.pageBack();
    await wait(tester, 0.6);
    await tester.pageBack();
    await wait(tester, 5);

    // Settings: no key here, and the ear split is saved.
    await tester.tap(find.byTooltip('Settings'));
    await wait(tester, 0.6);
    await tester.tap(find.text('Keys'));
    await wait(tester, 0.6);
    expect(find.text('Key missing'), findsNWidgets(3));
    await tester.tap(find.text('Audio'));
    await wait(tester, 0.6);
    await tester.tap(find.descendant(of: find.byType(SettingsView), matching: find.text('Both Ears')));
    await tester.pump();
    expect(controller.settings.earSplit, EarSplit.both);
    expect(paths.settings.readAsStringSync(), contains('"ear_split": "both"'));
    await tester.tap(find.byKey(const ValueKey('close-settings-sheet')));
    await wait(tester, 1);
  });

  testWidgets('a call whose journal could not be written to its end: the screen says it is not saved', (tester) async {
    final dir = Directory.systemTemp.createTempSync('lt2_app_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final clock = _TesterClock(tester);
    var full = false;
    final ops = FileOps(
        pause: (_) {},
        beforeAttempt: (_) {
          if (full) throw const FileSystemException('disk full (fake)');
        });
    final paths = AppPaths.inFolder(dir, Directory(joinPath(dir.path, 'sessions')));
    final controller = AppController(paths: paths, clock: clock, backend: FakeAudio(clock), ops: ops);
    controller.setEngine(EngineChoice.offlineDemo);

    await tester.pumpWidget(LiveTranslatorApp(controller: controller));
    await tester.tap(find.byKey(const ValueKey('start-stop')));
    await wait(tester, 4);
    full = true;
    await tester.tap(find.byKey(const ValueKey('start-stop')));
    await wait(tester, 3);

    expect(controller.session!.status, SessionStatus.stopped);
    expect(find.textContaining('saved in History'), findsNothing);
    expect(find.textContaining('Stopped'), findsOneWidget);
    expect(find.textContaining('This call is not saved'), findsOneWidget);
    expect(find.textContaining('disk full'), findsOneWidget);
    await wait(tester, 5);

    // The disk takes writes again. Opening History writes the waiting lines: the call is there whole, and back on
    // the main screen it is saved.
    full = false;
    await tester.tap(find.byTooltip('History'));
    await wait(tester, 0.6);
    expect(tester.takeException(), isNull);
    expect(find.textContaining('not stopped'), findsNothing);
    await tester.pageBack();
    await wait(tester, 0.6);
    expect(find.textContaining('saved in History'), findsOneWidget);
    expect(find.textContaining('This call is not saved'), findsNothing);
  });

  testWidgets('Settings shows a saved output device that is not connected as that, not as System default',
      (tester) async {
    tester.view.physicalSize = const Size(1100, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final dir = Directory.systemTemp.createTempSync('lt2_app_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final clock = _TesterClock(tester);
    final audio = FakeAudio(clock);
    final paths = AppPaths.inFolder(dir, Directory(joinPath(dir.path, 'sessions')));
    final controller =
        AppController(paths: paths, clock: clock, backend: audio, ops: FileOps(pause: (_) {}), windows: true);
    expect(controller.saveSettings(controller.settings.copyWith(outputDeviceId: 'dev-headset')), isNull);
    audio.devices = const [PlaybackDeviceInfo(id: 'dev-speakers', name: 'Speakers', isDefault: true)];

    await tester.pumpWidget(MaterialApp(home: SettingsView(controller: controller, initialTab: 1)));
    DropdownButton<String> output()
        => tester.widgetList<DropdownButton<String>>(find.byType(DropdownButton<String>)).last;
    expect(output().value, 'dev-headset');
    expect(find.text('The saved device (not connected)'), findsOneWidget);
    expect(find.text('System default'), findsNothing, reason: 'it is in the list, and not what is chosen');

    // The way out: choose System default, and the missing device leaves the list.
    await tester.tap(find.text('The saved device (not connected)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('System default').last);
    await tester.pumpAndSettle();
    expect([controller.settings.outputDeviceId, output().value], ['', '']);
    expect(find.text('The saved device (not connected)'), findsNothing);
  });

  testWidgets('Settings says where a recording is kept, where copies go and which one Delete removes', (tester) async {
    tester.view.physicalSize = const Size(1100, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final dir = Directory.systemTemp.createTempSync('lt2_app_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final clock = _TesterClock(tester);
    final paths = AppPaths.inFolder(dir, Directory(joinPath(dir.path, 'sessions')));
    final controller =
        AppController(paths: paths, clock: clock, backend: FakeAudio(clock), ops: FileOps(pause: (_) {}));

    await tester.pumpWidget(MaterialApp(home: SettingsView(controller: controller)));
    final text = tester.widget<Text>(find.textContaining('16 kHz WAV')).data!;
    expect(text, contains('Microphone recording is off by default for new installs.'));
    expect(text, contains('Text transcripts stay in History on this device until you delete them'));
    expect(text, contains('saved audio (translated voice clips and optional microphone recordings) '
        'is pruned automatically after 14 days or 1.5 GB (latest call under 14 days kept).'));
    expect(text, isNot(contains('translated voice clips stay in History')));
    expect(text, contains('in its sessions folder on this device'));
    expect(text, contains('copied off the device (from the phone to the PC, over USB)'));
    expect(text, contains('Delete in History removes only the files on the device where it is pressed'));
    expect(text, isNot(contains('It stays on this device')));
  });

  testWidgets('a History sentence with both buttons and every mark fits a phone-width screen', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final dir = Directory.systemTemp.createTempSync('lt2_narrow_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final sessions = Directory(joinPath(dir.path, 'sessions'))..createSync();
    const id = 'session_2026-12-06_100000_000';
    File(joinPath(sessions.path, '$id.jsonl')).writeAsStringSync([
      {'type': 'session_start', 'started_at': '2026-12-06T10:00:00.000', 'mode': 'live', 'recording': '$id.wav'},
      {'type': 'sentence', 'id': 's1', 'turn_id': 't1', 'lang': 'en', 'heard_text': 'We need 48 boxes by Friday.',
          'start_sample': 16000, 'end_sample': 48000, 'reheard': true},
      {'type': 'sentence_update', 'id': 's1', 'translated_text': '我们周五之前需要45箱。', 'translation_broken': true,
          'voice_wav': '${id}_audio/s1_voice.wav', 'figures': {'verdict': 'differ'}, 'state': 'played'},
    ].map(jsonEncode).join('\n'));
    final controller = AppController(paths: AppPaths.inFolder(dir, sessions), windows: true);
    final summary = controller.listCalls().single;
    await tester.pumpWidget(MaterialApp(home: CallView(controller: controller, summary: summary)));
    expect(tester.takeException(), isNull, reason: 'nothing overflows');
    for (final label in ['Heard', 'Voice', 'translation cut', 'Figures differ', 're-heard']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
  });

  // Android 17 on the S23 draws the app edge to edge, under its navigation bar (48 px here): the end of a scrolling
  // screen stays above the bar. With no bar (0, as on Windows) the end is where it was before the fix (measured
  // 2026-12-07 at 4c68341).
  for (final (inset, bottom) in [(0.0, 748.0), (48.0, 780.0 - 48)]) {
    testWidgets('Settings scrolls to its last line above a navigation bar of $inset px', (tester) async {
      phone(tester, inset);
      final dir = Directory.systemTemp.createTempSync('lt2_inset_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final controller = AppController(paths: AppPaths.inFolder(dir, Directory(joinPath(dir.path, 'sessions'))),
          backend: FakeAudio(_TesterClock(tester)), windows: false);
      await tester.pumpWidget(MaterialApp(home: SettingsView(controller: controller)));
      final end = await bottomAtEnd(tester, find.byType(SettingsView), find.textContaining('Calls are kept in'));
      expect(tester.takeException(), isNull);
      expect(end, inset == 0 ? bottom : lessThanOrEqualTo(bottom));
    });
  }

  for (final (inset, bottom) in [(0.0, 768.0), (48.0, 780.0 - 48)]) {
    testWidgets("a call's sentences in History scroll to the last above a navigation bar of $inset px", (tester) async {
      phone(tester, inset);
      final dir = Directory.systemTemp.createTempSync('lt2_inset_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final sessions = Directory(joinPath(dir.path, 'sessions'))..createSync();
      const id = 'session_2026-12-07_100000_000';
      File(joinPath(sessions.path, '$id.jsonl')).writeAsStringSync([
        {'type': 'session_start', 'started_at': '2026-12-07T10:00:00.000', 'mode': 'live'},
        for (var i = 1; i <= 12; i++)
          {'type': 'sentence', 'id': 's$i', 'turn_id': 't$i', 'lang': 'en', 'heard_text': 'Sentence $i.',
              'translated_text': '第$i句。', 'state': 'played'},
      ].map(jsonEncode).join('\n'));
      final controller = AppController(paths: AppPaths.inFolder(dir, sessions), windows: false);
      await tester.pumpWidget(
          MaterialApp(home: CallView(controller: controller, summary: controller.listCalls().single)));
      final last = find.ancestor(of: find.text('Sentence 12.'), matching: find.byType(Card));
      final end = await bottomAtEnd(tester, find.byType(CallView), last);
      expect(tester.takeException(), isNull);
      expect(end, inset == 0 ? bottom : lessThanOrEqualTo(bottom));
    });
  }

  // A selected offline demo stays silent even when live credentials are present.
  const demo = ValueKey('demo'), startStop = ValueKey('start-stop');

  testWidgets('with a key, the entry runs the offline demo: no microphone, no request; Start still runs a live call',
      (tester) async {
    final t = _Keyed(tester);
    addTearDown(() => t.dir.deleteSync(recursive: true));
    final c = t.controller;
    await tester.pumpWidget(LiveTranslatorApp(controller: c));
    expect(find.text('Start Live Translation'), findsOneWidget);

    c.setEngine(EngineChoice.offlineDemo);
    await tester.pump();
    await tester.tap(find.byKey(startStop));
    await wait(tester, 7);
    expect([c.session!.mode, c.running], ['offline_demo', true]);
    expect(find.text('Hello, thank you for meeting me today.'), findsOneWidget);
    expect(find.byKey(demo), findsNothing, reason: 'while the demo runs there is only Stop');
    await tester.tap(find.byKey(startStop));
    await wait(tester, 3);
    expect(c.session!.status, SessionStatus.stopped);
    expect([t.liveCallParts, t.audio.pushes], [
      [0, 0, 0, 0, 0, 0],
      0
    ], reason: 'no stages, no microphone, no request, no output, no sound');

    c.setEngine(EngineChoice.qwenLive);
    await tester.pump();
    expect(find.byKey(demo), findsNothing);
    await tester.tap(find.byKey(startStop));
    await wait(tester, 6);
    expect([c.session!.mode, c.running, t.mics.single.starts], ['live', true, 1]);
    expect(t.liveCallParts, [1, 1, 1, 1, 1, 1]);
    await tester.tap(find.byKey(startStop));
    await wait(tester, 5);
    expect(c.session!.status, SessionStatus.stopped);
  });

  testWidgets('a live engine with a saved key has a single Start action', (tester) async {
    final t = _Keyed(tester);
    addTearDown(() => t.dir.deleteSync(recursive: true));
    await tester.pumpWidget(LiveTranslatorApp(controller: t.controller));
    expect(find.byKey(startStop), findsOneWidget);
    expect(find.byKey(demo), findsNothing);
  });

  testWidgets("with a stopped call's lines still waiting, the entry tries to save them first, as Start does",
      (tester) async {
    final t = _Keyed(tester);
    addTearDown(() => t.dir.deleteSync(recursive: true));
    final c = t.controller;
    await tester.pumpWidget(LiveTranslatorApp(controller: c));

    /// A live call whose writes fail from second 3 on; it is stopped at second 6 with lines waiting.
    Future<String> notSaved() async {
      await tester.tap(find.byKey(startStop));
      await wait(tester, 3);
      t.full = true;
      await wait(tester, 3);
      await tester.tap(find.byKey(startStop));
      await wait(tester, 5);
      expect([c.session!.mode, c.session!.status, c.unsavedLines > 0], ['live', SessionStatus.stopped, true]);
      expect(find.textContaining('This call is not saved'), findsOneWidget);
      return c.session!.journal.callId;
    }

    // The disk takes writes again: the entry writes the waiting lines, then the demo takes the call's place.
    final first = await notSaved();
    t.full = false;
    unawaited(c.start(demo: true));
    await wait(tester, 1);
    expect([c.session!.mode, c.error], ['offline_demo', null]);
    expect(c.loadCall(first)!.end, isNotNull, reason: 'the stopped call is saved whole');
    await tester.tap(find.byKey(startStop));
    await wait(tester, 3);

    // The disk still refuses: the waiting lines are lost, and the screen says so in Start's words.
    await notSaved();
    final waiting = c.unsavedLines;
    unawaited(c.start(demo: true));
    await wait(tester, 1);
    expect(c.session!.mode, 'offline_demo');
    expect(find.text('The call before this one was not saved: $waiting lines are lost.'), findsOneWidget);
    t.full = false;
    await tester.tap(find.byKey(startStop));
    await wait(tester, 5);
  });
}
