// P2g: the silent device check in Settings, on the fake microphone and the fake output. Nothing here reaches a
// provider, a real device or a speaker.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/audio/foreground.dart';
import 'package:live_translator_2/config/paths.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/clock.dart';
import 'package:live_translator_2/pipeline/devices.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/ui/app.dart';
import 'package:live_translator_2/ui/controller.dart';
import 'package:live_translator_2/ui/settings_view.dart';

import 'fakes/fake_audio.dart';
import 'fakes/fake_recognizer.dart';
import 'fakes/fake_translator.dart';
import 'fakes/fake_voice.dart';
import 'fakes/json_map.dart';

/// The pipeline clock on the widget test's fake time.
class _TesterClock implements Clock {
  _TesterClock(this.tester) : _start = tester.binding.clock.now();

  final WidgetTester tester;
  final DateTime _start;

  /// Time that passed in a call that blocks (a slow open), which fake time does not see.
  int skew = 0;

  @override
  int get nowMs => tester.binding.clock.now().difference(_start).inMilliseconds + skew;

  @override
  DateTime get wallNow => tester.binding.clock.now();
}

/// The fake mixer, also counting every sample the output is given and those that are not zero. It can be [broken]
/// (its pushes, its health read and its close throw), refuse the pushes of one lane ([refuseLane]), fail its next
/// close only ([failNextClose]), and an open can do something meanwhile ([onOpen]).
class _CountingAudio extends FakeAudio {
  _CountingAudio(super.clock);

  int samples = 0, notZero = 0;
  bool broken = false, failNextClose = false;
  int? refuseLane;
  void Function()? onOpen;

  @override
  int openOutput(
      {String? deviceId, int sampleRate = 24000, int bufferMs = 30000, int prerollMs = 320, int stereoMode = 0}) {
    onOpen?.call();
    return super.openOutput(
        deviceId: deviceId, sampleRate: sampleRate, bufferMs: bufferMs, prerollMs: prerollMs, stereoMode: stereoMode);
  }

  @override
  int pushLane(int handle, int lane, Float32List monoSamples) {
    if (broken) throw StateError('push failed (fake)');
    if (lane == refuseLane) return -1;
    samples += monoSamples.length;
    notZero += monoSamples.where((x) => x != 0).length;
    return super.pushLane(handle, lane, monoSamples);
  }

  @override
  bool isOutputHealthy(int handle) => broken ? throw StateError('output gone (fake)') : super.isOutputHealthy(handle);

  @override
  void closeOutput(int handle) {
    super.closeOutput(handle);
    if (broken || failNextClose) {
      failNextClose = false;
      throw StateError('close failed (fake)');
    }
  }
}

/// Android's foreground service, counted; its stop can take a while, fail, or never return ([hangStop]).
class _Foreground extends ForegroundService {
  int starts = 0, stops = 0;
  bool on = false, failStop = false, hangStop = false;
  Duration stopDelay = Duration.zero;
  int activeOwner = 0;
  Completer<void>? stopReply;

  @override
  Future<bool> start({String title = '', String text = '', int owner = 0}) async {
    starts++;
    activeOwner = owner;
    return on = true;
  }

  @override
  Future<void> stop({int owner = 0}) async {
    if (hangStop) await Completer<void>().future;
    if (stopReply case final reply?) await reply.future;
    if (stopDelay > Duration.zero) await Future<void>.delayed(stopDelay);
    stops++;
    if (activeOwner == owner) on = false;
    if (failStop) throw StateError('the service did not stop (fake)');
  }
}

/// The microphone as the real one: the foreground service starts before capture. It can give each frame [times]
/// over, give a [burst] of samples at once, and its stop can fail or never return (after stopping).
class _Mic extends FakeMic implements PermissionMic {
  _Mic(this.beforeCapture);

  final Future<void> Function() beforeCapture;
  final StreamController<Uint8List> _frames = StreamController<Uint8List>();
  int times = 1;
  bool failStop = false, hangStop = false;
  Completer<void>? openReply;
  Future<void> Function()? permission;
  @override
  Future<void> requestPermission() async { await permission?.call(); }

  void burst(int ms) => _frames.add(Uint8List(ms * 16 * 2)); // 16 samples a millisecond

  @override
  Future<Stream<Uint8List>> start() async {
    await requestPermission();
    return startPermitted();
  }

  @override
  Future<Stream<Uint8List>> startPermitted() async {
    if (!failStart) await beforeCapture();
    if (openReply case final reply?) await reply.future;
    (await super.start()).listen((f) {
      for (var i = 0; i < times; i++) {
        _frames.add(f);
      }
    }, onError: _frames.addError, onDone: _frames.close);
    return _frames.stream;
  }

  @override
  Future<void> stop() async {
    await super.stop();
    if (failStop) throw StateError('the microphone is stuck (fake)');
    if (hangStop) await Completer<void>().future;
  }
}

/// Every socket the code under test tries to open is counted and refused.
final class _NoSockets extends IOOverrides {
  int tries = 0;

  @override
  Future<Socket> socketConnect(host, int port, {sourceAddress, int sourcePort = 0, Duration? timeout}) {
    tries++;
    throw const SocketException('no socket in the device check (test)');
  }

  @override
  Future<ConnectionTask<Socket>> socketStartConnect(host, int port, {sourceAddress, int sourcePort = 0}) {
    tries++;
    throw const SocketException('no socket in the device check (test)');
  }
}

/// Every HTTP client made is counted.
class _CountingHttp extends HttpOverrides {
  int clients = 0;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    clients++;
    return super.createHttpClient(context);
  }
}

/// The app with a key, as on Homer's PC, on fake stages, a fake microphone and the fake mixer. It counts what a live
/// call would make or reach: stages, microphones, connections, requests, opened outputs.
class _Harness {
  _Harness(WidgetTester tester, {this.micAway = false}) : clock = _TesterClock(tester) {
    audio = _CountingAudio(clock);
    controller = AppController(
      paths: AppPaths.inFolder(dir, Directory(joinPath(dir.path, 'sessions'))),
      clock: clock,
      backend: audio,
      ops: FileOps(pause: (_) {}),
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
      mic: (before) {
        final mic = _Mic(before)
          ..away = micAway
          ..failStop = micStopFails;
        onMic?.call(mic);
        mics.add(mic);
        return mic;
      },
      foreground: foreground,
    );
    expect(controller.saveKey('sk-fake-key-for-tests'), isNull);
    // Not the default split, so the check is seen to take the one Settings holds.
    expect(controller.saveSettings(controller.settings.copyWith(earSplit: EarSplit.enLeft)), isNull);
  }

  final Directory dir = Directory.systemTemp.createTempSync('lt2_check_');
  final _TesterClock clock;
  final bool micAway;
  late final _CountingAudio audio;
  late final AppController controller;
  final FakeRecognizer recognizer = FakeRecognizer([Utterance('Good morning.', at: 1.0, seconds: 1.0)]);
  final FakeTranslator translator = FakeTranslator(answers: {'Good morning.': '早上好。'});
  final FakeVoice voice = FakeVoice();
  final List<_Mic> mics = [];
  final _Foreground foreground = _Foreground();
  bool micStopFails = false;
  void Function(_Mic mic)? onMic; // sets up each microphone the check makes
  int stagesMade = 0;

  List<int> get liveCallParts => [
        stagesMade,
        mics.length,
        recognizer.connectCalls,
        translator.requests.length,
        voice.requests.length,
        audio.opens,
      ];

  /// The saved file, read back.
  Map<String, Object?> get saved => jsonDecode(controller.deviceCheckFile.readAsStringSync()) as Map<String, Object?>;
}

Future<void> wait(WidgetTester tester, double seconds) async {
  for (var ms = 0; ms < seconds * 1000; ms += 100) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// What [f] gave, after one pump and without awaiting it: a check that fake time alone would end fails the test
/// at once instead of hanging it.
Future<Object?> ended(WidgetTester tester, Future<Object?> f) async {
  var (done, value) = (false, null as Object?);
  unawaited(f.then((v) {
    (done, value) = (true, v);
  }));
  await tester.pump();
  expect(done, isTrue, reason: 'it has not ended');
  return value;
}

const check = ValueKey('device-check');

/// Settings, tall enough that the check's tile is built.
Future<void> openSettings(WidgetTester tester, AppController c) async {
  tester.view.physicalSize = const Size(1100, 2400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(home: SettingsView(controller: c, initialTab: 1)));
  await tester.ensureVisible(find.byKey(check));
}

/// Presses Check and waits [end] seconds for the check to end, doing [during] [at] seconds in; returns what the screen
/// shows.
Future<String> _runCheck(WidgetTester tester, _Harness t,
    {double at = 2, double end = 6, void Function()? during}) async {
  await tester.tap(find.byKey(check));
  await tester.pump();
  expect(find.text('Checking for 5 s...'), findsOneWidget);
  expect(t.controller.busy, isTrue);
  await wait(tester, at);
  during?.call();
  await wait(tester, end - at);
  expect(t.controller.busy, isFalse);
  expect(t.controller.lastDeviceCheck, t.saved);
  final output = t.saved['output'] as JsonMap;
  expect(find.text('Audio Output: ${output['passed'] == true ? 'OK' : output['error']}'), findsOneWidget);
  if (find.textContaining('"microphone"').evaluate().isEmpty) {
    await tester.tap(find.text('Technical details (JSON)'));
    await tester.pumpAndSettle();
  }
  final shown = tester.widget<Text>(find.textContaining('"microphone"')).data!;
  final path = t.controller.deviceCheckFile.path;
  expect(shown, '${t.controller.deviceCheckFile.readAsStringSync().trimRight()}\nSaved to $path',
      reason: 'the screen shows what was saved, and where');
  return shown;
}

void main() {
  testWidgets('a desktop exit during a conversation saves session_end within three seconds despite stuck cleanup',
      (tester) async {
    final t = _Harness(tester), c = t.controller;
    addTearDown(() => t.dir.deleteSync(recursive: true));
    await tester.pumpWidget(LiveTranslatorApp(controller: c));
    unawaited(c.start());
    await wait(tester, 1.6);
    final id = c.session!.journal.callId;
    t.foreground.hangStop = true;
    t.mics.single.hangStop = true;
    final exit = tester.binding.handleRequestAppExit();
    await wait(tester, 3);
    expect((await exit).name, 'exit');
    expect(c.loadCall(id)?.end?['type'], 'session_end');
    expect(t.audio.closes, 1);
    await wait(tester, 3);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  });

  testWidgets('a hung native open releases Start and a late microphone is stopped without joining the next check',
      (tester) async {
    final t = _Harness(tester), reply = Completer<void>();
    addTearDown(() => t.dir.deleteSync(recursive: true));
    t.onMic = (m) => m.openReply = reply;
    final result = t.controller.checkDevices();
    await wait(tester, 8.3);
    expect((await ended(tester, result) as JsonMap)['microphone'], containsPair('passed', false));
    expect((t.saved['microphone'] as JsonMap)['error'], contains('3000 ms'));
    expect(t.controller.busy, isFalse);
    t.onMic = null;
    final next = t.controller.checkDevices();
    await wait(tester, 0.2);
    reply.complete();
    await wait(tester, 5);
    expect((await ended(tester, next) as JsonMap)['microphone'], containsPair('passed', true));
    expect(t.mics.first.stops, 2);
  });
  testWidgets('Check takes over after a stuck Stop and ignores a double-tap throughout its own teardown',
      (tester) async {
    final t = _Harness(tester), c = t.controller;
    addTearDown(() => t.dir.deleteSync(recursive: true));
    unawaited(c.start());
    await wait(tester, 0.3);
    final old = t.foreground.activeOwner, reply = t.foreground.stopReply = Completer<void>();
    unawaited(c.stop());
    await wait(tester, 0.2);
    final result = c.checkDevices();
    expect(await c.checkDevices(), isNull);
    await wait(tester, 3);
    expect(t.foreground.activeOwner, greaterThan(old));
    expect(t.mics, hasLength(2));
    reply.complete();
    await tester.pump();
    expect(t.foreground.on, isTrue);
    t.foreground.stopReply = null;
    t.foreground.stopDelay = const Duration(seconds: 1);
    await wait(tester, 5);
    expect(c.busy, isTrue);
    expect(await c.checkDevices(), isNull);
    await wait(tester, 1.1);
    expect(await ended(tester, result), isA<JsonMap>());
    expect([t.foreground.starts, t.foreground.on, t.mics.length], [2, false, 2]);
  });

  testWidgets('a pass: 16 kHz samples from the microphone, silence taken by the output with the ear split of Settings',
      (tester) async {
    final t = _Harness(tester);
    addTearDown(() => t.dir.deleteSync(recursive: true));
    await openSettings(tester, t.controller);
    final shown = await _runCheck(tester, t);

    final saved = t.saved;
    final mic = saved['microphone'] as JsonMap, out = saved['output'] as JsonMap;
    expect([mic['passed'], mic['expected'], mic['read_ms'], mic['rate_hz'], mic['error']],
        [true, 80000, 5000, 16000, null]);
    expect(mic['samples'] as int, inInclusiveRange(78400, 80000), reason: '49 or 50 frames of 100 ms');
    expect(out, {
      'passed': true,
      'device': '',
      'ear_split': 'enLeft',
      'rate_hz': 24000,
      'silence_ms_each_ear': 1000,
      'refused_pushes': 0,
      'error': null,
    });
    expect([saved['build'], saved['platform']], [appVersion, Platform.operatingSystem]);
    expect(DateTime.parse(saved['checked_at'] as String), isNotNull);
    expect(shown, contains('"samples": ${mic['samples']}'));
    expect(RegExp('"passed": true').allMatches(shown).length, 2);

    // The output was opened as Settings says, and everything is closed again.
    expect([t.audio.stereoMode, t.audio.openedRate, t.audio.openedDevice], [EarSplit.enLeft.nativeMode, 24000, null]);
    expect([t.mics.single.starts, t.mics.single.stops, t.audio.opens, t.controller.mixer.isOpen], [1, 1, 1, false]);
    expect(t.audio.pushedMs, [1000, 1000], reason: 'a second of silence on each ear');
  });

  testWidgets('a microphone that gives nothing, and one that does not start, fail; the output still passes',
      (tester) async {
    final t = _Harness(tester, micAway: true);
    addTearDown(() => t.dir.deleteSync(recursive: true));
    await openSettings(tester, t.controller);
    await _runCheck(tester, t);
    var mic = t.saved['microphone'] as JsonMap;
    expect([mic['passed'], mic['samples'], mic['error']], [false, 0, '0 of 80000 samples came.']);
    expect((t.saved['output'] as JsonMap)['passed'], isTrue);
    expect(find.textContaining('"passed": false'), findsOneWidget);

    // The next check's microphone refuses to start (no permission, or busy): failed, with its error.
    final failing = FakeMic()..failStart = true;
    final c = AppController(
      paths: t.controller.paths,
      clock: t.clock,
      backend: t.audio,
      ops: FileOps(pause: (_) {}),
      windows: true,
      mic: (_) => failing,
    );
    await tester.pumpWidget(MaterialApp(home: SettingsView(controller: c, initialTab: 1)));
    await tester.ensureVisible(find.byKey(check));
    await tester.tap(find.byKey(check));
    await wait(tester, 6);
    mic = jsonDecode(c.deviceCheckFile.readAsStringSync())['microphone'] as JsonMap;
    expect([mic['passed'], mic['samples'], mic['error']], [false, 0, 'Bad state: microphone busy (fake)']);
    expect(find.text('Microphone: Bad state: microphone busy (fake)'), findsOneWidget);
    expect(find.byIcon(Icons.error_outline), findsOneWidget);
  });

  testWidgets('an output that does not open fails, with its reason; the microphone still passes', (tester) async {
    final t = _Harness(tester);
    addTearDown(() => t.dir.deleteSync(recursive: true));
    t.audio.openResult = -5;
    await openSettings(tester, t.controller);
    final shown = await _runCheck(tester, t);
    final out = t.saved['output'] as JsonMap;
    expect([out['passed'], out['silence_ms_each_ear'], out['error']],
        [false, 0, 'The audio output could not be opened (code -5).']);
    expect((t.saved['microphone'] as JsonMap)['passed'], isTrue);
    expect(shown, contains('could not be opened (code -5)'));
    expect(t.audio.pushes, 0);
  });

  testWidgets('the check opens no connection and gives the output only zeros; no call starts while it runs',
      (tester) async {
    final sockets = _NoSockets(), http = _CountingHttp();
    final (ioBefore, httpBefore) = (IOOverrides.current, HttpOverrides.current);
    IOOverrides.global = sockets;
    HttpOverrides.global = http;
    addTearDown(() {
      IOOverrides.global = ioBefore;
      HttpOverrides.global = httpBefore;
    });
    final t = _Harness(tester);
    addTearDown(() => t.dir.deleteSync(recursive: true));
    final c = t.controller;
    await openSettings(tester, c);
    await tester.tap(find.byKey(check));
    await wait(tester, 1);

    // While it runs: Start, the demo entry and a second check do nothing.
    unawaited(c.start()); // not awaited: a call that did start would wait on fake time
    unawaited(c.start(demo: true));
    await tester.pump(const Duration(milliseconds: 300));
    final second = c.checkDevices();
    expect([c.session, t.stagesMade, t.mics.length], [null, 0, 1]);
    expect(await ended(tester, second), isNull);
    expect(tester.widget<OutlinedButton>(find.byKey(check)).onPressed, isNull);
    await wait(tester, 5);
    expect(c.busy, isFalse);

    expect(t.liveCallParts, [0, 1, 0, 0, 0, 1], reason: 'one microphone and one output; no stage, no request');
    expect([sockets.tries, http.clients], [0, 0], reason: 'no socket, no HTTP client');
    expect(t.audio.samples, 2 * 24000, reason: 'a second at 24 kHz on each ear');
    expect(t.audio.notZero, 0, reason: 'every sample given to the output is zero');
  });

  testWidgets('the check does not run while a call runs or stops', (tester) async {
    final t = _Harness(tester);
    addTearDown(() => t.dir.deleteSync(recursive: true));
    final c = t.controller;
    await c.start(demo: true);
    await wait(tester, 2);
    expect(c.running, isTrue);
    // A check that ran would make its microphone at once, before its first wait.
    var check = c.checkDevices();
    expect([t.mics.length, c.running], [0, true]);
    expect(await ended(tester, check), isNull);
    unawaited(c.stop());
    expect(c.stopping, isTrue);
    check = c.checkDevices();
    expect([t.mics.length, c.stopping], [0, true]);
    expect(await ended(tester, check), isNull);
    await wait(tester, 5);
    expect(c.session!.status, SessionStatus.stopped);
    expect([t.mics.length, t.audio.opens, c.deviceCheckFile.existsSync()], [0, 0, false]);
  });

  // The fixes of the check's review (finding 1 to 7 of its vote).

  testWidgets('a microphone stream that fails halfway fails the microphone, with its error', (tester) async {
    final t = _Harness(tester);
    addTearDown(() => t.dir.deleteSync(recursive: true));
    await openSettings(tester, t.controller);
    final shown = await _runCheck(tester, t, during: () => t.mics.single.fail(StateError('the capture failed (fake)')));
    final mic = t.saved['microphone'] as JsonMap;
    expect([mic['passed'], mic['error']], [false, 'Bad state: the capture failed (fake)']);
    expect(mic['samples'] as int, inInclusiveRange(78400, 80000), reason: 'enough samples: the error fails it');
    expect([(t.saved['output'] as JsonMap)['passed'], shown], [true, contains('the capture failed (fake)')]);
  });

  testWidgets('each step of the clean-up runs whatever the others did; the result is saved, shown and says what failed',
      (tester) async {
    final t = _Harness(tester);
    addTearDown(() => t.dir.deleteSync(recursive: true));
    await openSettings(tester, t.controller);
    await _runCheck(tester, t); // a pass first: its "Saved" text must not be what shows after the next
    t.audio.broken = true;
    t.micStopFails = true;
    t.foreground
      ..failStop = true
      ..stopDelay = const Duration(milliseconds: 600);
    final shown = await _runCheck(tester, t, at: 5.3, during: () {
      expect([t.controller.busy, t.foreground.stops], [true, 1], reason: 'busy while the service is still stopping');
    });
    expect(t.mics.length, 2);
    final (mic, out) = (t.saved['microphone'] as JsonMap, t.saved['output'] as JsonMap);
    expect([out['passed'], out['silence_ms_each_ear'], out['error']], [
      false,
      0,
      'The output did not take the silence: Bad state: push failed (fake) '
          'The output could not be read: Bad state: output gone (fake) '
          'The output did not close: Bad state: close failed (fake)',
    ]);
    expect([mic['passed'], mic['error']], [
      false,
      'The microphone did not stop: Bad state: the microphone is stuck (fake) '
          'The foreground service did not stop: Bad state: the service did not stop (fake)',
    ]);
    expect([t.audio.closes, t.mics.last.stops, t.foreground.stops, t.foreground.on], [2, 1, 2, false],
        reason: 'the output closed, the microphone stopped and the service stopped, each tried');
    expect(shown, contains('the service did not stop (fake)'));
  });

  testWidgets('a check pressed right after a call\'s Stop waits for that call\'s clean-up, and is busy meanwhile',
      (tester) async {
    final t = _Harness(tester);
    addTearDown(() => t.dir.deleteSync(recursive: true));
    final c = t.controller;
    t.foreground.stopDelay = const Duration(milliseconds: 500);
    unawaited(c.start()); // a live call on the fake stages; not awaited, as it waits on fake time
    await wait(tester, 2);
    expect([c.running, t.foreground.on, t.mics.length], [true, true, 1]);
    unawaited(c.stop());
    for (var i = 0; i < 300 && c.session!.status != SessionStatus.stopped; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect([c.session!.status, c.busy, t.foreground.stops], [SessionStatus.stopped, false, 0],
        reason: 'the call has stopped; its service stop is still under way');
    final result = c.checkDevices();
    expect([c.busy, t.mics.length], [true, 1], reason: 'busy, and no microphone before the call\'s clean-up is over');
    await wait(tester, 2);
    expect([t.mics.length, t.foreground.stops, t.foreground.on], [2, 1, true],
        reason: 'the check\'s service runs: the call\'s late stop came before it');
    await wait(tester, 4);
    expect((await ended(tester, result) as JsonMap)['microphone'], containsPair('passed', true));
    expect([c.busy, t.foreground.starts, t.foreground.stops, t.foreground.on], [false, 2, 2, false]);
  });

  testWidgets('a stream that ends before the read is over fails and says so', (tester) async {
    final t = _Harness(tester);
    addTearDown(() => t.dir.deleteSync(recursive: true));
    await openSettings(tester, t.controller);
    await _runCheck(tester, t, at: 4.5, during: () => t.mics.single.end());
    final mic = t.saved['microphone'] as JsonMap;
    expect([mic['passed'], mic['samples'], mic['expected'], mic['error']],
        [false, 72000, 80000, 'The stream ended at 4500 of 5000 ms. 72000 of 80000 samples came.'],
        reason: '90% of the samples: within the band, but the stream ended early');
  });

  testWidgets('a microphone that gives far too many samples fails, and says how many', (tester) async {
    final t = _Harness(tester);
    addTearDown(() => t.dir.deleteSync(recursive: true));
    await openSettings(tester, t.controller);
    await _runCheck(tester, t, at: 0, during: () => t.mics.single.times = 2); // each frame twice: 32 kHz
    final mic = t.saved['microphone'] as JsonMap;
    expect(mic['samples'] as int, inInclusiveRange(156800, 160000));
    expect([mic['passed'], mic['error']], [false, '${mic['samples']} of 80000 samples came.']);
  });

  testWidgets('the read is measured on the app\'s clock: a slow open makes it no longer, and the file says how long',
      (tester) async {
    final t = _Harness(tester);
    addTearDown(() => t.dir.deleteSync(recursive: true));
    t.audio.onOpen = () {
      t.clock.skew += 6000; // the open blocks 6 s: the capture gives those samples all at once after it
      t.mics.single.burst(6000);
    };
    await openSettings(tester, t.controller);
    await _runCheck(tester, t);
    final mic = t.saved['microphone'] as JsonMap;
    expect([mic['read_ms'], mic['expected'], mic['samples'], mic['passed'], mic['error']],
        [6120, 97920, 97600, true, null], reason: 'one frame in 120 ms, then 6 s at once; the read ends there');
    expect((t.saved['output'] as JsonMap)['passed'], isTrue);
  });

  testWidgets('pushes the output refused: the output fails, and no silence is said to be taken', (tester) async {
    final t = _Harness(tester);
    addTearDown(() => t.dir.deleteSync(recursive: true));
    t.audio.refusePushes = true;
    await openSettings(tester, t.controller);
    await _runCheck(tester, t);
    final out = t.saved['output'] as JsonMap;
    expect([out['passed'], out['refused_pushes'], out['silence_ms_each_ear'], out['error']],
        [false, 2, 0, 'The output refused 2 of its 2 pushes of silence.']);
    expect((t.saved['microphone'] as JsonMap)['passed'], isTrue);
  });

  testWidgets('the output device of Settings is the one opened; the service, microphone and output end after',
      (tester) async {
    final t = _Harness(tester);
    addTearDown(() => t.dir.deleteSync(recursive: true));
    final c = t.controller;
    expect(c.saveSettings(c.settings.copyWith(outputDeviceId: 'dev-headset')), isNull);
    await openSettings(tester, c);
    await _runCheck(tester, t, during: () => expect(t.foreground.on, isTrue));
    expect([(t.saved['output'] as JsonMap)['passed'], (t.saved['output'] as JsonMap)['device']], [true, 'dev-headset']);
    expect([t.audio.openedDevice, t.audio.opens, t.audio.closes], ['dev-headset', 1, 1]);
    expect([t.foreground.starts, t.foreground.stops, t.foreground.on], [1, 1, false]);
    expect([t.mics.single.starts, t.mics.single.stops], [1, 1]);
  });

  testWidgets('a fault of the output after a good open fails the output, with the fault', (tester) async {
    final t = _Harness(tester);
    addTearDown(() => t.dir.deleteSync(recursive: true));
    await openSettings(tester, t.controller);
    await _runCheck(tester, t, during: t.audio.stop); // the device behind the output stopped (earbuds gone)
    final out = t.saved['output'] as JsonMap;
    expect([out['passed'], out['silence_ms_each_ear'], out['error']], [false, 1000, 'stopped']);
    expect((t.saved['microphone'] as JsonMap)['passed'], isTrue);
  });

  // The second round of fixes (points 1 to 5 of its vote).

  testWidgets('a clean-up step that never ends is left after 3 s, named; the steps after it run, the result is saved',
      (tester) async {
    final t = _Harness(tester)..onMic = (m) => m.hangStop = true;
    addTearDown(() => t.dir.deleteSync(recursive: true));
    await openSettings(tester, t.controller);
    // The read ends at 5 s; the microphone's stop never returns, and is left at 8 s.
    await _runCheck(tester, t, at: 7.5, end: 9, during: () {
      expect([t.controller.busy, t.foreground.stops, t.audio.closes], [true, 0, 1]);
    });
    var mic = t.saved['microphone'] as JsonMap;
    expect([mic['passed'], mic['error']], [false, 'The microphone did not stop: it had not ended after 3000 ms.']);
    expect(mic['samples'] as int, inInclusiveRange(78400, 80000));
    expect((t.saved['output'] as JsonMap)['passed'], isTrue);
    expect([t.mics.single.stops, t.foreground.stops, t.foreground.on], [1, 1, false],
        reason: 'the service is stopped after the microphone\'s stop is left');

    // The next check's service stop never returns either: both are named, and the check ends at 11 s.
    t.foreground.hangStop = true;
    await _runCheck(tester, t, at: 10.5, end: 12, during: () => expect(t.controller.busy, isTrue));
    mic = t.saved['microphone'] as JsonMap;
    expect(mic['error'], 'The microphone did not stop: it had not ended after 3000 ms. '
        'The foreground service did not stop: it had not ended after 3000 ms.');
    expect([t.mics.length, t.audio.closes, t.controller.mixer.isOpen], [2, 2, false]);
  });

  testWidgets('a microphone whose start fails after 6 s: no read is stated, and the output still gets its 5 s',
      (tester) async {
    final t = _Harness(tester)
      ..onMic = (m) => m.permission = () async {
        await Future<void>.delayed(const Duration(seconds: 6));
        throw StateError('permission denied (fake)');
      };
    addTearDown(() => t.dir.deleteSync(recursive: true));
    await openSettings(tester, t.controller);
    await _runCheck(tester, t, at: 10.5, end: 12, during: () {
      expect([t.controller.mixer.isOpen, t.audio.closes], [true, 0], reason: 'opened at 6.12 s, closed at 11 s');
    });
    expect(t.saved['microphone'], {
      'passed': false,
      'samples': 0,
      'expected': 0,
      'read_ms': 0,
      'rate_hz': 16000,
      'error': 'Bad state: permission denied (fake)',
    });
    final out = t.saved['output'] as JsonMap;
    expect([out['passed'], out['silence_ms_each_ear'], out['error']], [true, 1000, null]);
    expect([t.audio.opens, t.audio.closes], [1, 1]);
  });

  testWidgets('a microphone slow to start: its 5 s are counted from when its start returned', (tester) async {
    final t = _Harness(tester)..onMic = (m) => m.startDelay = const Duration(seconds: 2);
    addTearDown(() => t.dir.deleteSync(recursive: true));
    await openSettings(tester, t.controller);
    await _runCheck(tester, t, end: 8);
    final mic = t.saved['microphone'] as JsonMap;
    expect([mic['passed'], mic['read_ms'], mic['expected'], mic['error']], [true, 5000, 80000, null]);
    expect(mic['samples'] as int, inInclusiveRange(78400, 80000));
  });

  testWidgets('one ear refused, the other taken: the output fails, and says how many were refused', (tester) async {
    final t = _Harness(tester);
    addTearDown(() => t.dir.deleteSync(recursive: true));
    t.audio.refuseLane = 0;
    await openSettings(tester, t.controller);
    await _runCheck(tester, t);
    final out = t.saved['output'] as JsonMap;
    expect([out['passed'], out['refused_pushes'], out['silence_ms_each_ear'], out['error']],
        [false, 1, 0, 'The output refused 1 of its 2 pushes of silence.']);
    expect(t.audio.pushedMs, [0, 1000], reason: 'the other ear took its second');
    expect((t.saved['microphone'] as JsonMap)['passed'], isTrue);
  });

  testWidgets('an output whose open throws fails, with the error; the microphone is still read, all is cleaned up',
      (tester) async {
    final t = _Harness(tester);
    addTearDown(() => t.dir.deleteSync(recursive: true));
    expect(t.controller.mixer.open(), isTrue); // an output left open (a replay) whose close then throws:
    t.audio.failNextClose = true; // the check's open closes it first, and throws
    await openSettings(tester, t.controller);
    await _runCheck(tester, t);
    final out = t.saved['output'] as JsonMap;
    expect([out['passed'], out['silence_ms_each_ear'], out['error']],
        [false, 0, 'The output did not open: Bad state: close failed (fake)']);
    expect((t.saved['microphone'] as JsonMap)['passed'], isTrue);
    expect([t.controller.mixer.isOpen, t.mics.single.stops, t.foreground.on], [false, 1, false]);
  });

  testWidgets('a start that fails after it started the foreground service: the service is stopped after',
      (tester) async {
    final t = _Harness(tester)..onMic = (m) => m.failStarts = 1;
    addTearDown(() => t.dir.deleteSync(recursive: true));
    await openSettings(tester, t.controller);
    await _runCheck(tester, t);
    final mic = t.saved['microphone'] as JsonMap;
    expect([mic['passed'], mic['read_ms'], mic['error']], [false, 0, 'Bad state: microphone busy (fake)']);
    expect([t.foreground.starts, t.foreground.stops, t.foreground.on], [1, 1, false]);
  });
}
