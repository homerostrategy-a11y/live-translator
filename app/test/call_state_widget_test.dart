/// The live view's line for the call's state, on the real screen: a live call on fake stages, a
/// fake microphone and a fake output, run by the app's own controller. Nothing reaches a provider,
/// a device or a speaker.
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/config/paths.dart';
import 'package:live_translator_2/pipeline/clock.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/ui/app.dart';
import 'package:live_translator_2/ui/controller.dart';

import 'fakes/harness.dart';

const String noMicrophone = 'The microphone is giving no sound.';
const String noOutput = 'No audio output: translations are text only until it is back.';
const String noRecognizer = 'No connection to the speech recognizer: reconnecting.';

/// The pipeline clock on the widget test's fake time.
class TesterClock implements Clock {
  TesterClock(this.tester) : _start = tester.binding.clock.now();

  final WidgetTester tester;
  final DateTime _start;

  @override
  int get nowMs => tester.binding.clock.now().difference(_start).inMilliseconds;

  @override
  DateTime get wallNow => tester.binding.clock.now();
}

void main() {
  testWidgets('the live view says in one line what the call lacks, the microphone first and with Resume, '
      'and the line goes away by itself', (tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final dir = Directory.systemTemp.createTempSync('lt2_state_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final clock = TesterClock(tester);
    final audio = FakeAudio(clock);
    final recognizer = FakeRecognizer([Utterance('Good morning.', at: 1.0, seconds: 1.0)])
      ..connectDelay = const Duration(milliseconds: 1400)..failConnects = 1;
    final mic = FakeMic();
    final controller = AppController(
      paths: AppPaths.inFolder(dir, Directory(joinPath(dir.path, 'sessions'))),
      clock: clock,
      backend: audio,
      ops: FileOps(pause: (_) {}),
      windows: true,
      stages: (keys, settings) => (
        recognizer: recognizer,
        translator: FakeTranslator(),
        voice: FakeVoice(),
        prices: const StagePrices(),
        setup: const {'endpoint_host': 'fake'},
        close: () {},
      ),
      mic: (before) => mic,
    );
    expect(controller.saveKey('sk-fake-key-for-tests'), isNull);

    /// Lets the call run for [seconds], then draws the screen as it is.
    Future<void> wait(double seconds) => tester.pump(Duration(milliseconds: (seconds * 1000).round()));

    final line = find.byKey(const ValueKey('call-state'));
    final resume = find.widgetWithText(TextButton, 'Resume');

    await tester.pumpWidget(LiveTranslatorApp(controller: controller));
    await tester.tap(find.byKey(const ValueKey('start-stop')));
    await tester.pump();
    await wait(0.9);
    expect(line, findsNothing);
    await wait(0.2);
    expect(find.text('Connecting to speech service…'), findsOneWidget);
    expect(find.text(noRecognizer), findsNothing);
    await wait(0.4);
    expect(find.text(noRecognizer), findsOneWidget);
    expect(find.text('Connecting to speech service…'), findsNothing);
    await wait(1.5);
    recognizer.connectDelay = Duration.zero;
    expect(find.text('Stop Live Translation'), findsOneWidget);
    expect(find.text('Good morning.'), findsOneWidget);
    expect(audio.opens, 1, reason: 'a live call: the output is open');
    expect(line, findsNothing, reason: 'nothing is wrong');

    // The microphone: the system takes it (a phone call). The watch notices after 2 s.
    mic.away = true;
    await wait(1.5);
    expect(line, findsNothing);
    await wait(1.5);
    expect(find.text(noMicrophone), findsOneWidget);
    expect(resume, findsOneWidget);

    // Resume stops the capture and opens it again. It still gives nothing, so the line stays.
    await tester.tap(resume);
    await wait(0.5);
    expect((mic.starts, mic.stops), (2, 1));
    expect(find.text(noMicrophone), findsOneWidget);
    mic.away = false;
    await wait(0.3);
    expect(line, findsNothing, reason: 'samples came: the line went by itself');

    // The output: the earbuds go, and cannot be opened again for a while. Seen at the next look, every 5 s.
    audio
      ..stop()
      ..openResult = -3;
    await wait(5);
    expect(find.text(noOutput), findsOneWidget);
    expect(resume, findsNothing, reason: 'Resume is the microphone\'s');
    audio.openResult = 3;
    await wait(5);
    expect(line, findsNothing);

    // The recognizer: a reconnect at once shows nothing, at any moment of it.
    recognizer.current.drop();
    for (var i = 0; i < 20; i++) {
      await wait(0.1);
      expect(line, findsNothing);
    }
    expect(recognizer.connections, hasLength(2));
    // One that takes 3.5 s (three tries fail) shows after a second, until the connection is open.
    await wait(5);
    recognizer
      ..failConnects = 3
      ..current.drop();
    await wait(0.9);
    expect(line, findsNothing, reason: 'under a second');
    await wait(0.2);
    expect(find.text(noRecognizer), findsOneWidget);
    expect(resume, findsNothing);
    await wait(2.3);
    expect(find.text(noRecognizer), findsOneWidget);
    await wait(0.2);
    expect(line, findsNothing);
    expect(recognizer.connections, hasLength(3));

    // All three at once: one line, the microphone first.
    mic.away = true;
    audio
      ..stop()
      ..openResult = -3;
    recognizer
      ..failConnects = 1000
      ..current.drop();
    await wait(6);
    expect(find.text('$noMicrophone $noOutput $noRecognizer'), findsOneWidget);
    expect(line, findsOneWidget);
    expect(resume, findsOneWidget);

    // Stop: the line is the running call's.
    await tester.tap(find.byKey(const ValueKey('start-stop')));
    await wait(3);
    expect(controller.session!.status, SessionStatus.stopped);
    expect(line, findsNothing);
    await tester.pump(const Duration(seconds: 15)); // the fakes' leftover timers run out
  });
}
